// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {ERC20, IERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

contract VqALCX is ERC20, IERC4626, ReentrancyGuard {
    using SafeERC20 for IERC20;

    struct Bucket {
        uint256 capacity;
        uint256 rate;
        uint256 head;
        uint256 tail;
        uint256 pendingAmount;
        uint256 lastDripTime;
        uint256 availableBudget;
        uint256 availableAuctionCapacity;
    }

    struct Request {
        address owner;
        uint256 amount;
        uint256 filled;
        uint256 claimed;
        bool cancelled;
    }

    IERC20 internal immutable _asset;

    function asset() public view returns (address) {
        return address(_asset);
    }

    address public governanceAddress;
    address public authorizedAuctioneer;
    address private _pendingGovernance;
    address private _pendingAuctioneer;

    uint256 public constant MAX_CANCELLATION_PENALTY_BPS = 500;
    uint256 public constant MAX_BPS = 10000;
    // OC-3 overflow bound: rate * elapsed must never overflow the drip accumulator
    uint256 public constant MAX_BUCKET_RATE = 1_000_000e18;
    uint256 public cancellationPenaltyBps = 100;

    // incremental, not balance - totalSupply: that also counts queued deposit escrow
    uint256 public protocolRevenue;

    // outstanding deposit principal: requested, not yet claimed or cancelled
    uint256 public depositLiability;

    // Max queue entries one drip may touch: bounds drip gas. Surplus budget beyond the
    // pending amount banks to auctions immediately; the rest carries (INV-Q-3: a
    // window's budget is granted exactly once).
    uint256 public constant MAX_DRIP_ENTRIES = 100;

    bool public paused;

    Bucket public depositBucket;
    Bucket public withdrawBucket;

    mapping(uint256 => Request) public depositRequests;
    mapping(uint256 => Request) public withdrawRequests;
    mapping(address => uint256[]) public depositRequestIds;
    mapping(address => uint256[]) public withdrawRequestIds;

    event DepositRequested(uint256 indexed requestId, address indexed owner, uint256 amount);
    event WithdrawRequested(uint256 indexed requestId, address indexed owner, uint256 amount);
    event DepositRequestCancelled(uint256 indexed requestId, uint256 penalty);
    event WithdrawRequestCancelled(uint256 indexed requestId, uint256 penalty);
    event GovernanceAddressChanged(address indexed oldAddress, address indexed newAddress);
    event AuthorizedAuctioneerChanged(address indexed oldAuctioneer, address indexed newAuctioneer);
    event BucketParamsUpdated(bool isDeposit, uint256 rate, uint256 capacity);
    event AuctionFillExecuted(address indexed to, uint256 amount);
    event AuctionBurnExecuted(address indexed from, uint256 amount);
    event PendingGovernanceProposed(address indexed newGovernance);
    event GovernanceAccepted(address indexed newGovernance);
    event PendingAuctioneerProposed(address indexed newAuctioneer);
    event AuctioneerAccepted(address indexed newAuctioneer);
    event CancellationPenaltyUpdated(uint256 penaltyBps);
    event PauseChanged(bool paused);
    event RevenueHarvested(address indexed to, uint256 amount);

    error NotGovernance();
    error NotAuctioneer();
    error CapacityExceeded();
    error NotRequestOwner();
    error AlreadyFulfilled();
    error AlreadyCancelled();
    error RequestNotFulfillable();
    error ZeroAddress();
    error ZeroAmount();
    error EnforcedPause();
    error PayoutExceedsBurn();
    error InvalidBucketParams();
    error InvalidPenalty();
    error ExceedsProtocolRevenue();

    constructor(address asset_, address governance_, address auctioneer_) ERC20("veQueue ALCX", "vqALCX") {
        if (asset_ == address(0) || governance_ == address(0)) revert ZeroAddress();
        _asset = IERC20(asset_);
        governanceAddress = governance_;
        // auctioneer can be address(0) initially
        authorizedAuctioneer = auctioneer_;

        depositBucket.lastDripTime = block.timestamp;
        withdrawBucket.lastDripTime = block.timestamp;
    }

    modifier onlyGovernance() {
        if (msg.sender != governanceAddress) revert NotGovernance();
        _;
    }

    modifier onlyAuctioneer() {
        if (msg.sender != authorizedAuctioneer) revert NotAuctioneer();
        _;
    }

    modifier whenNotPaused() {
        if (paused) revert EnforcedPause();
        _;
    }

    function _dripBucket(Bucket storage b, mapping(uint256 => Request) storage requests) internal {
        uint256 elapsed = block.timestamp - b.lastDripTime;
        if (elapsed != 0) {
            // Grant the window's budget exactly once and always advance the clock:
            // the unspent portion persists in availableBudget, so a capped call can
            // never re-derive budget it already spent (INV-Q-3).
            b.availableBudget += b.rate * elapsed;
            b.lastDripTime = block.timestamp;
        }

        uint256 budget = b.availableBudget;
        uint256 processed;

        while (budget > 0 && b.head < b.tail) {
            if (processed == MAX_DRIP_ENTRIES) {
                // Queue longer than one call's budget: continue on the next call.
                break;
            }
            Request storage req = requests[b.head];
            uint256 remaining = req.amount - req.filled;
            if (req.cancelled || remaining == 0) {
                b.head++;
                processed++;
                continue;
            }
            uint256 take = remaining > budget ? budget : remaining;
            req.filled += take;
            budget -= take;
            b.pendingAmount -= take;
            if (req.filled == req.amount) {
                b.head++;
            }
            processed++;
        }

        b.availableBudget = 0;
        if (budget > b.pendingAmount) {
            // Bank the surplus the queue can never consume (empty queue, or a call
            // capped with entries left): the queue keeps only what its pending
            // amount can absorb, so dust backlogs cannot hoard auction budget.
            b.availableAuctionCapacity += budget - b.pendingAmount;
            b.availableBudget = b.pendingAmount;
        } else {
            b.availableBudget = budget;
        }
    }

    function _dripDepositBucket() internal {
        _dripBucket(depositBucket, depositRequests);
    }

    function _dripWithdrawBucket() internal {
        _dripBucket(withdrawBucket, withdrawRequests);
    }

    function _drip() internal {
        _dripDepositBucket();
        _dripWithdrawBucket();
    }

    function requestDeposit(uint256 assets) external nonReentrant whenNotPaused returns (uint256 requestId) {
        if (assets == 0) revert ZeroAmount();
        _dripDepositBucket();
        Bucket storage b = depositBucket;
        if (b.pendingAmount + assets > b.capacity) revert CapacityExceeded();

        _asset.safeTransferFrom(msg.sender, address(this), assets);

        requestId = b.tail++;
        depositRequests[requestId] =
            Request({owner: msg.sender, amount: assets, filled: 0, claimed: 0, cancelled: false});
        depositRequestIds[msg.sender].push(requestId);
        b.pendingAmount += assets;
        depositLiability += assets;

        emit DepositRequested(requestId, msg.sender, assets);
    }

    function requestWithdraw(uint256 assets) external nonReentrant whenNotPaused returns (uint256 requestId) {
        if (assets == 0) revert ZeroAmount();
        _dripWithdrawBucket();
        Bucket storage b = withdrawBucket;
        if (b.pendingAmount + assets > b.capacity) revert CapacityExceeded();

        _transfer(msg.sender, address(this), assets);

        requestId = b.tail++;
        withdrawRequests[requestId] =
            Request({owner: msg.sender, amount: assets, filled: 0, claimed: 0, cancelled: false});
        withdrawRequestIds[msg.sender].push(requestId);
        b.pendingAmount += assets;

        emit WithdrawRequested(requestId, msg.sender, assets);
    }

    function cancelDepositRequest(uint256 requestId) external nonReentrant {
        _dripDepositBucket();
        Request storage req = depositRequests[requestId];
        if (req.owner != msg.sender) revert NotRequestOwner();
        if (req.cancelled) revert AlreadyCancelled();
        uint256 remaining = req.amount - req.filled;
        if (remaining == 0) revert AlreadyFulfilled();

        uint256 penalty = (remaining * cancellationPenaltyBps) / MAX_BPS;
        // refund uses the watermark including this claim: her exit must be ratio-neutral
        uint256 refund = _scaled(remaining - penalty);

        req.cancelled = true;
        depositBucket.pendingAmount -= remaining;
        depositLiability -= remaining;

        if (refund > 0) {
            _asset.safeTransfer(msg.sender, refund);
        }
        protocolRevenue += penalty;

        emit DepositRequestCancelled(requestId, penalty);
    }

    function cancelWithdrawRequest(uint256 requestId) external nonReentrant {
        _dripWithdrawBucket();
        Request storage req = withdrawRequests[requestId];
        if (req.owner != msg.sender) revert NotRequestOwner();
        if (req.cancelled) revert AlreadyCancelled();
        uint256 remaining = req.amount - req.filled;
        if (remaining == 0) revert AlreadyFulfilled();

        req.cancelled = true;
        withdrawBucket.pendingAmount -= remaining;

        uint256 penalty = (remaining * cancellationPenaltyBps) / MAX_BPS;
        uint256 refund = remaining - penalty;
        if (penalty > 0) {
            _burn(address(this), penalty);
        }
        if (refund > 0) {
            _transfer(address(this), msg.sender, refund);
        }
        protocolRevenue += penalty; // backing of the burned shares stays

        emit WithdrawRequestCancelled(requestId, penalty);
    }

    function totalAssets() public view returns (uint256) {
        return _asset.balanceOf(address(this));
    }

    // QG-2 pro-rata watermark, 1e18 = 1:1: balance / (totalSupply + depositLiability) when short
    function watermark() public view returns (uint256) {
        uint256 claims = totalSupply() + depositLiability;
        uint256 assets = _asset.balanceOf(address(this));
        return assets >= claims ? 1e18 : (assets * 1e18) / claims;
    }

    function _scaled(uint256 amount) internal view returns (uint256) {
        return (amount * watermark()) / 1e18;
    }

    function convertToShares(uint256 assets) public pure returns (uint256) {
        return assets; // 1:1 at watermark
    }

    function convertToAssets(uint256 shares) public view returns (uint256) {
        return _scaled(shares); // 1:1 at watermark, pro-rata when underwater
    }

    function maxDeposit(address) public view returns (uint256) {
        // Quoted for msg.sender: deposit()/mint() claim from the caller's requests,
        // so the largest amount a single claim can execute is the caller's largest
        // single-request claimable (aggregating requests would overstate it).
        return _largestClaimable(depositRequests, depositRequestIds[msg.sender]);
    }

    function previewDeposit(uint256 assets) public pure returns (uint256) {
        return assets; // 1:1
    }

    function deposit(uint256 assets, address receiver) public nonReentrant returns (uint256) {
        if (assets == 0) revert ZeroAmount();
        _drip();
        (bool found, uint256 requestId) = _findClaimableRequest(depositRequests, depositRequestIds[msg.sender], assets);
        if (!found) revert RequestNotFulfillable();
        return _claimDeposit(requestId, assets, receiver);
    }

    // direct claim: skips the per-account history scan for frequent users
    function depositById(uint256 requestId, uint256 assets, address receiver) public nonReentrant returns (uint256) {
        if (assets == 0) revert ZeroAmount();
        _drip();
        return _claimDeposit(requestId, assets, receiver);
    }

    function maxMint(address receiver) public view returns (uint256) {
        return maxDeposit(receiver);
    }

    function previewMint(uint256 shares) public pure returns (uint256) {
        return shares; // 1:1
    }

    function mint(uint256 shares, address receiver) public nonReentrant returns (uint256) {
        if (shares == 0) revert ZeroAmount();
        _drip();
        (bool found, uint256 requestId) = _findClaimableRequest(depositRequests, depositRequestIds[msg.sender], shares);
        if (!found) revert RequestNotFulfillable();
        return _claimDeposit(requestId, shares, receiver);
    }

    function maxWithdraw(address owner) public view returns (uint256) {
        return _scaled(_largestClaimable(withdrawRequests, withdrawRequestIds[owner]));
    }

    function previewWithdraw(uint256 assets) public view returns (uint256) {
        uint256 w = watermark();
        if (w == 0) return assets == 0 ? 0 : type(uint256).max; // no backing: unattainable
        return (assets * 1e18 + w - 1) / w; // round up: burn no fewer shares than needed
    }

    function withdraw(uint256 assets, address receiver, address owner) public nonReentrant returns (uint256) {
        if (assets == 0) revert ZeroAmount();
        _drip();
        uint256 shares = previewWithdraw(assets);
        (bool found, uint256 requestId) = _findClaimableRequest(withdrawRequests, withdrawRequestIds[owner], shares);
        if (!found) revert RequestNotFulfillable();
        _claimWithdraw(requestId, shares, assets, receiver, owner);
        return shares;
    }

    // direct claim: skips the per-account history scan for frequent users
    function withdrawById(uint256 requestId, uint256 assets, address receiver, address owner)
        external
        nonReentrant
        returns (uint256)
    {
        if (assets == 0) revert ZeroAmount();
        _drip();
        uint256 shares = previewWithdraw(assets);
        _claimWithdraw(requestId, shares, assets, receiver, owner);
        return shares;
    }

    function maxRedeem(address owner) public view returns (uint256) {
        return _largestClaimable(withdrawRequests, withdrawRequestIds[owner]);
    }

    function previewRedeem(uint256 shares) public view returns (uint256) {
        return _scaled(shares);
    }

    function redeem(uint256 shares, address receiver, address owner) public nonReentrant returns (uint256) {
        if (shares == 0) revert ZeroAmount();
        _drip();
        (bool found, uint256 requestId) = _findClaimableRequest(withdrawRequests, withdrawRequestIds[owner], shares);
        if (!found) revert RequestNotFulfillable();
        return _claimWithdraw(requestId, shares, _scaled(shares), receiver, owner);
    }

    function _claimDeposit(uint256 requestId, uint256 amount, address receiver) internal returns (uint256) {
        Request storage req = depositRequests[requestId];
        if (req.owner != msg.sender) revert NotRequestOwner();
        if (req.filled - req.claimed < amount) revert RequestNotFulfillable();

        req.claimed += amount;
        depositLiability -= amount;

        _mint(receiver, amount);
        emit Deposit(msg.sender, receiver, amount, amount);
        return amount;
    }

    function _claimWithdraw(uint256 requestId, uint256 shares, uint256 assets, address receiver, address owner)
        internal
        returns (uint256)
    {
        Request storage req = withdrawRequests[requestId];
        if (req.owner != owner) revert NotRequestOwner();
        if (req.filled - req.claimed < shares) revert RequestNotFulfillable();

        req.claimed += shares;

        if (msg.sender != owner) {
            _spendAllowance(owner, msg.sender, shares);
        }

        _burn(address(this), shares);
        _asset.safeTransfer(receiver, assets);
        emit Withdraw(msg.sender, receiver, owner, assets, shares);
        return assets;
    }

    function _findClaimableRequest(
        mapping(uint256 => Request) storage requests,
        uint256[] storage ids,
        uint256 minAmount
    ) internal view returns (bool found, uint256 requestId) {
        for (uint256 i = 0; i < ids.length; i++) {
            Request storage req = requests[ids[i]];
            uint256 claimable = req.filled - req.claimed;
            if (claimable >= minAmount && claimable > 0) {
                return (true, ids[i]);
            }
        }
        return (false, 0);
    }

    function _largestClaimable(mapping(uint256 => Request) storage requests, uint256[] storage ids)
        internal
        view
        returns (uint256 largest)
    {
        for (uint256 i = 0; i < ids.length; i++) {
            uint256 claimable = requests[ids[i]].filled - requests[ids[i]].claimed;
            if (claimable > largest) {
                largest = claimable;
            }
        }
    }

    function mintViaAuction(address to, uint256 amount) external onlyAuctioneer whenNotPaused {
        _dripDepositBucket();
        Bucket storage b = depositBucket;
        require(b.availableAuctionCapacity >= amount, "auction capacity exceeded");
        b.availableAuctionCapacity -= amount;

        _mint(to, amount);
        emit AuctionFillExecuted(to, amount);
        emit Deposit(msg.sender, to, amount, amount);
    }

    function burnViaAuction(address winner, uint256 burnAmount, uint256 payoutAmount) external onlyAuctioneer {
        if (payoutAmount > burnAmount) revert PayoutExceedsBurn();
        _dripWithdrawBucket();
        Bucket storage b = withdrawBucket;
        require(b.availableAuctionCapacity >= burnAmount, "auction capacity exceeded");
        b.availableAuctionCapacity -= burnAmount;

        // INV-WM-6: price the payout with the exiting claim still counted, like _claimWithdraw
        uint256 payout = _scaled(payoutAmount);
        _burn(authorizedAuctioneer, burnAmount);
        protocolRevenue += burnAmount - payoutAmount; // discount stays in the vault
        _asset.safeTransfer(winner, payout);
        emit AuctionBurnExecuted(winner, burnAmount);
        emit Withdraw(msg.sender, winner, authorizedAuctioneer, payout, burnAmount);
    }

    function setDepositBucketParams(uint256 rate, uint256 capacity) external onlyGovernance {
        if (rate == 0 || rate > MAX_BUCKET_RATE) revert InvalidBucketParams();
        _dripDepositBucket();
        if (capacity < depositBucket.pendingAmount) revert InvalidBucketParams();
        if (rate != depositBucket.rate && depositBucket.rate != 0) {
            // Auction credit and carried drip budget are denominated in rate-seconds:
            // rebase both when the rate changes so accumulated credit cannot outlive
            // a governance rate cut (and is not re-priced by a raise).
            depositBucket.availableAuctionCapacity =
                (depositBucket.availableAuctionCapacity * rate) / depositBucket.rate;
            depositBucket.availableBudget = (depositBucket.availableBudget * rate) / depositBucket.rate;
        }
        depositBucket.rate = rate;
        depositBucket.capacity = capacity;
        emit BucketParamsUpdated(true, rate, capacity);
    }

    function setWithdrawBucketParams(uint256 rate, uint256 capacity) external onlyGovernance {
        if (rate == 0 || rate > MAX_BUCKET_RATE) revert InvalidBucketParams();
        _dripWithdrawBucket();
        if (capacity < withdrawBucket.pendingAmount) revert InvalidBucketParams();
        if (rate != withdrawBucket.rate && withdrawBucket.rate != 0) {
            withdrawBucket.availableAuctionCapacity =
                (withdrawBucket.availableAuctionCapacity * rate) / withdrawBucket.rate;
            withdrawBucket.availableBudget = (withdrawBucket.availableBudget * rate) / withdrawBucket.rate;
        }
        withdrawBucket.rate = rate;
        withdrawBucket.capacity = capacity;
        emit BucketParamsUpdated(false, rate, capacity);
    }

    function setCancellationPenaltyBps(uint256 penaltyBps) external onlyGovernance {
        if (penaltyBps > MAX_CANCELLATION_PENALTY_BPS) revert InvalidPenalty();
        cancellationPenaltyBps = penaltyBps;
        emit CancellationPenaltyUpdated(penaltyBps);
    }

    function harvestRevenue(uint256 amount) external onlyGovernance {
        uint256 balance = _asset.balanceOf(address(this));
        uint256 claims = totalSupply() + depositLiability;
        // revenue is junior: no harvest while underwater or beyond the real surplus
        if (amount > protocolRevenue || balance < claims || amount > balance - claims) {
            revert ExceedsProtocolRevenue();
        }
        protocolRevenue -= amount;
        _asset.safeTransfer(msg.sender, amount);
        emit RevenueHarvested(msg.sender, amount);
    }

    function proposeGovernance(address newGovernance) external onlyGovernance {
        if (newGovernance == address(0)) revert ZeroAddress();
        _pendingGovernance = newGovernance;
        emit PendingGovernanceProposed(newGovernance);
    }

    function acceptGovernance() external {
        if (msg.sender != _pendingGovernance) revert NotGovernance();
        emit GovernanceAddressChanged(governanceAddress, msg.sender);
        emit GovernanceAccepted(msg.sender);
        governanceAddress = msg.sender;
        _pendingGovernance = address(0);
    }

    function proposeAuctioneer(address newAuctioneer) external onlyGovernance {
        if (newAuctioneer == address(0)) revert ZeroAddress();
        _pendingAuctioneer = newAuctioneer;
        emit PendingAuctioneerProposed(newAuctioneer);
    }

    function acceptAuctioneer() external {
        if (msg.sender != _pendingAuctioneer) revert NotAuctioneer();
        emit AuthorizedAuctioneerChanged(authorizedAuctioneer, msg.sender);
        emit AuctioneerAccepted(msg.sender);
        authorizedAuctioneer = msg.sender;
        _pendingAuctioneer = address(0);
    }

    function pause() external onlyGovernance {
        paused = true;
        emit PauseChanged(true);
    }

    function unpause() external onlyGovernance {
        paused = false;
        emit PauseChanged(false);
    }

    function drip() external {
        _drip();
    }

    function depositQueueDepth() external view returns (uint256) {
        return depositBucket.pendingAmount;
    }

    function withdrawQueueDepth() external view returns (uint256) {
        return withdrawBucket.pendingAmount;
    }

    function depositBucketRate() external view returns (uint256) {
        return depositBucket.rate;
    }

    function depositBucketCapacity() external view returns (uint256) {
        return depositBucket.capacity;
    }

    function withdrawBucketRate() external view returns (uint256) {
        return withdrawBucket.rate;
    }

    function withdrawBucketCapacity() external view returns (uint256) {
        return withdrawBucket.capacity;
    }

    function depositAuctionCapacity() external view returns (uint256) {
        return depositBucket.availableAuctionCapacity;
    }

    function withdrawAuctionCapacity() external view returns (uint256) {
        return withdrawBucket.availableAuctionCapacity;
    }

    function getDepositRequest(uint256 requestId) external view returns (Request memory) {
        return depositRequests[requestId];
    }

    function getWithdrawRequest(uint256 requestId) external view returns (Request memory) {
        return withdrawRequests[requestId];
    }
}
