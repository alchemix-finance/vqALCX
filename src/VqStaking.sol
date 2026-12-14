// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {VotesExtended} from "@openzeppelin/contracts/governance/utils/VotesExtended.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title VqStaking — DAO adapter for governance participation and reward distribution
/// @notice Users stake vqALCX here to get voting power (VotesExtended) and earn rewards.
/// @notice No receipt token — balances tracked internally (TC-5).
/// @notice Timestamp-based clock (TC-3).
/// @notice Rewards are push-based: anyone transfers reward tokens to this contract,
///         and the balance delta is lazily accrued into rewardPerShare. Donors can
///         call notifyDonation() after transferring to reach freshly matured batches.
/// @notice The reward token must be non-rebasing and sender-fee-free: accrual is a
///         balance delta, so a balance that shrinks without a matching claim resyncs
///         the ledger (future accruals shrink) instead of distributing.
/// @notice Rewards accrue on per-account multipliers (bps) set by enlisted
///         participation oracles; warming stake earns at 10_000 bps until seasoned.
contract VqStaking is VotesExtended, ReentrancyGuard {
    using SafeERC20 for IERC20;
    using SafeERC20 for IERC20Metadata;

    IERC20Metadata public immutable vqALCX;
    IERC20 public immutable rewardToken;
    address public immutable governance;

    uint256 public constant REWARD_WARMUP = 1 days;
    uint256 public constant MAX_SWEEP_DAYS = 100;
    uint16 public constant MIN_MULTIPLIER_BPS = 5_000;
    uint16 public constant MAX_MULTIPLIER_BPS = 20_000;

    mapping(address => uint256) private _stakedBalances;
    mapping(address => uint256) private _warmingBalances;
    mapping(address => uint256) private _warmingDay;
    uint256 private _totalStaked;
    uint256 private _totalWarming;
    mapping(uint256 => uint256) private _maturing;
    mapping(uint256 => uint256) private _rpsAtDayStart;

    // Reward weight: seasoned stake × multiplier. Matured-but-unsettled warming counts at
    // 10_000 until the account's next settle, matching the 1x the denominator held since the sweep.
    mapping(address => uint16) private _multiplierBps; // 0 == 10_000 (unset)
    mapping(address => bool) public isOracle; // participation oracles, enlisted by governance
    uint256 private _totalWeight;

    uint256 public rewardPerShare;
    uint256 public constant SHARES_PRECISION = 1e18;

    mapping(address => uint256) public userRewardPerSharePaid;
    mapping(address => uint256) public accruedRewards;

    uint256 private _lastRewardBalance;
    uint256 private _rewardDeficit; // balance lost to a resync: creditable back before new rewards
    uint256 private _lastSweptDay;

    event Staked(address indexed user, uint256 amount);
    event Unstaked(address indexed user, uint256 amount);
    event RewardsAccrued(uint256 amount);
    event RewardsClaimed(address indexed user, uint256 amount);
    event MultiplierSet(address indexed account, uint16 bps);
    event OracleAdded(address indexed oracle);
    event OracleRemoved(address indexed oracle);

    error InsufficientBalance();
    error ZeroAmount();
    error SameRewardToken();
    error NotOracle();
    error MultiplierOutOfBounds();
    error LengthMismatch();
    error ZeroAddress();
    error NotGovernance();
    error AlreadyOracle();

    constructor(address _vqALCX, address _rewardToken, address _governance) EIP712("VqStaking", "1") {
        if (_vqALCX == address(0) || _rewardToken == address(0)) revert ZeroAddress();
        if (_vqALCX == _rewardToken) revert SameRewardToken();
        if (_governance == address(0)) revert ZeroAddress();
        vqALCX = IERC20Metadata(_vqALCX);
        rewardToken = IERC20(_rewardToken);
        governance = _governance;
        _lastSweptDay = block.timestamp / 1 days;
    }

    // Timestamp clock (TC-3)

    function clock() public view virtual override returns (uint48) {
        return uint48(block.timestamp);
    }

    // solhint-disable-next-line func-name-mixedcase
    function CLOCK_MODE() public view virtual override returns (string memory) {
        // ERC-6372 canonical descriptor for a block.timestamp clock
        return "mode=timestamp";
    }

    // TC-5: voting units are the internal staked balance (warming included)
    function _getVotingUnits(address account) internal view virtual override returns (uint256) {
        return _stakedBalances[account] + _warmingBalances[account];
    }

    function _dayStartRPS(uint256 day) private view returns (uint256) {
        uint256 checkpoint = _rpsAtDayStart[day];
        return checkpoint == 0 ? rewardPerShare : checkpoint - 1;
    }

    function _bps(address account) private view returns (uint256) {
        uint16 bps = _multiplierBps[account];
        return bps == 0 ? 10_000 : bps;
    }

    function _weightOf(uint256 amount, uint256 bps) private pure returns (uint256) {
        return (amount * bps) / 10_000;
    }

    /// @notice Accrues rewards based on reward token balance delta since last accrual.
    /// @dev Anyone can call this externally to update accounting at their own gas cost.
    function accrueRewards() external nonReentrant {
        _accrueRewards();
    }

    /// @notice Donor-push accrual: sweep maturity buckets first, then accrue the
    ///         pending delta, so a donation notified here reaches batches that
    ///         matured before it landed (plain transfers keep the lazy default).
    function notifyDonation() external nonReentrant {
        _sweepToToday();
        _accrueDelta();
    }

    function _accrueRewards() internal {
        _accrueDelta();
        _sweepToToday();
    }

    function _accrueDelta() private {
        uint256 currentBalance = rewardToken.balanceOf(address(this));
        if (currentBalance < _lastRewardBalance) {
            // non-monotonic reward token (negative rebase, sender-side fee): resync the
            // ledger instead of panicking, crediting the shortfall — a later balance
            // return up to the credit is restoration, not a donation
            _rewardDeficit += _lastRewardBalance - currentBalance;
            _lastRewardBalance = currentBalance;
            return;
        }
        uint256 newRewards = currentBalance - _lastRewardBalance;
        if (newRewards != 0 && _rewardDeficit != 0) {
            uint256 restored = newRewards < _rewardDeficit ? newRewards : _rewardDeficit;
            _rewardDeficit -= restored;
            // consume the restored fraction so it is never re-read as a delta
            _lastRewardBalance += restored;
            newRewards -= restored;
        }
        if (newRewards > 0 && _totalWeight > 0) {
            rewardPerShare += (newRewards * SHARES_PRECISION) / _totalWeight;
            _lastRewardBalance = currentBalance;
            emit RewardsAccrued(newRewards);
        }
    }

    function _sweepToToday() private {
        uint256 today = block.timestamp / 1 days;
        uint256 last = _lastSweptDay;
        for (uint256 i = 0; i < MAX_SWEEP_DAYS && last < today; ++i) {
            ++last;
            uint256 amount = _maturing[last];
            if (amount != 0) {
                _totalStaked += amount;
                // matured warming joins the denominator at 10_000 until the account settles
                _totalWeight += amount;
                _totalWarming -= amount;
                delete _maturing[last];
                // checkpoint read only for a maturity day, which had maturing stake at this sweep
                _rpsAtDayStart[last] = rewardPerShare + 1;
            }
        }
        _lastSweptDay = last;
    }

    function _updateUserRewards(address account) internal {
        _accrueRewards();
        uint256 balance = _stakedBalances[account];
        accruedRewards[
                account
            ] += (_weightOf(balance, _bps(account)) * (rewardPerShare - userRewardPerSharePaid[account]))
            / SHARES_PRECISION;
        uint256 warming = _warmingBalances[account];
        if (warming != 0 && _warmingDay[account] <= _lastSweptDay) {
            accruedRewards[account] += (warming * (rewardPerShare - _dayStartRPS(_warmingDay[account])))
                / SHARES_PRECISION;
            // the matured warming upgrades from 10_000 (denominator since the sweep) to the account's multiplier
            _totalWeight += _weightOf(balance + warming, _bps(account));
            _totalWeight -= _weightOf(balance, _bps(account)) + warming;
            _warmingBalances[account] = 0;
            _stakedBalances[account] = balance + warming;
        }
        userRewardPerSharePaid[account] = rewardPerShare;
    }

    function stake(uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();

        _updateUserRewards(msg.sender);

        vqALCX.safeTransferFrom(msg.sender, address(this), amount);

        uint256 existing = _warmingBalances[msg.sender];
        if (existing != 0) {
            _maturing[_warmingDay[msg.sender]] -= existing;
            _totalWarming -= existing;
        }

        uint256 maturity = block.timestamp + REWARD_WARMUP;
        uint256 day = maturity / 1 days;
        if (maturity % 1 days != 0) ++day;

        uint256 total = existing + amount;
        _warmingBalances[msg.sender] = total;
        _warmingDay[msg.sender] = day;
        _maturing[day] += total;
        _totalWarming += total;

        _transferVotingUnits(address(0), msg.sender, amount);

        // Staked-but-undelegated accounts hold zero votes in OZ Votes. Default to
        // self-delegation on first stake so voting power is live without a separate
        // delegate() call; explicit prior delegations are preserved.
        if (delegates(msg.sender) == address(0)) {
            _delegate(msg.sender, msg.sender);
        }

        emit Staked(msg.sender, amount);
    }

    function unstake(uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        if (_stakedBalances[msg.sender] + _warmingBalances[msg.sender] < amount) revert InsufficientBalance();

        _updateUserRewards(msg.sender);

        // Deduct from the seasoned balance first so the (immature) warm-up batch
        // keeps its place in line; unstake itself stays instant — no lockup.
        uint256 fromSeasoned = amount > _stakedBalances[msg.sender] ? _stakedBalances[msg.sender] : amount;
        if (fromSeasoned != 0) {
            _totalWeight += _weightOf(_stakedBalances[msg.sender] - fromSeasoned, _bps(msg.sender));
            _totalWeight -= _weightOf(_stakedBalances[msg.sender], _bps(msg.sender));
        }
        _stakedBalances[msg.sender] -= fromSeasoned;
        _totalStaked -= fromSeasoned;
        uint256 fromWarming = amount - fromSeasoned;
        if (fromWarming > 0) {
            _warmingBalances[msg.sender] -= fromWarming;
            _maturing[_warmingDay[msg.sender]] -= fromWarming;
            _totalWarming -= fromWarming;
        }

        _transferVotingUnits(msg.sender, address(0), amount);

        vqALCX.safeTransfer(msg.sender, amount);

        emit Unstaked(msg.sender, amount);
    }

    function stakedBalanceOf(address account) external view returns (uint256) {
        return _stakedBalances[account] + _warmingBalances[account];
    }

    function totalStaked() external view returns (uint256) {
        return _totalStaked + _totalWarming;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _getVotingUnits(account);
    }

    function getTotalSupply() external view returns (uint256) {
        return _getTotalSupply();
    }

    function name() external view returns (string memory) {
        return vqALCX.name();
    }

    function symbol() external view returns (string memory) {
        return vqALCX.symbol();
    }

    function decimals() external view returns (uint8) {
        return vqALCX.decimals();
    }

    function earned(address account) external view returns (uint256) {
        uint256 total = accruedRewards[account]
            + ((_weightOf(_stakedBalances[account], _bps(account)) * (rewardPerShare - userRewardPerSharePaid[account]))
                / SHARES_PRECISION);
        uint256 warming = _warmingBalances[account];
        if (warming != 0 && _warmingDay[account] <= block.timestamp / 1 days) {
            total += (warming * (rewardPerShare - _dayStartRPS(_warmingDay[account]))) / SHARES_PRECISION;
        }
        return total;
    }

    function lastRewardBalance() external view returns (uint256) {
        return _lastRewardBalance;
    }

    /// @notice Settles any account: credits what it has earned and applies its
    ///         multiplier to matured warming. Permissionless; it can only credit.
    function settle(address account) external nonReentrant {
        _updateUserRewards(account);
    }

    function claimRewards() external nonReentrant {
        _updateUserRewards(msg.sender);
        uint256 reward = accruedRewards[msg.sender];
        // Zero-reward claim is a no-op.
        if (reward == 0) return;

        accruedRewards[msg.sender] = 0;

        // Keep the ledger on the real balance. If a resync left the balance below the
        // entitlement, the transfer below reverts — the ledger write is moot.
        uint256 balance = rewardToken.balanceOf(address(this));
        _lastRewardBalance = balance > reward ? balance - reward : 0;

        rewardToken.safeTransfer(msg.sender, reward);

        emit RewardsClaimed(msg.sender, reward);
    }

    // ------------------------------------------------------------------
    // Reward multipliers (participation oracles, governance-managed)
    // ------------------------------------------------------------------

    modifier onlyGovernance() {
        if (msg.sender != governance) revert NotGovernance();
        _;
    }

    /// @notice Enlists a participation oracle (the DAO).
    /// @dev One-step is safe: a mistaken enlistment is reversible via removeOracle.
    function addOracle(address newOracle) external onlyGovernance {
        if (newOracle == address(0)) revert ZeroAddress();
        if (isOracle[newOracle]) revert AlreadyOracle();
        isOracle[newOracle] = true;
        emit OracleAdded(newOracle);
    }

    /// @notice Removes a participation oracle, e.g. after compromise.
    /// @dev Multipliers set before removal persist until another oracle changes them.
    function removeOracle(address oldOracle) external onlyGovernance {
        if (!isOracle[oldOracle]) revert NotOracle();
        isOracle[oldOracle] = false;
        emit OracleRemoved(oldOracle);
    }

    /// @notice Sets per-account reward multipliers, in bps of staked balance (10_000 = 1x).
    /// @dev Settles each account at its old weight first. Warming balances are unaffected
    ///      until they season; unset accounts (0) earn at 10_000. Entries already at the
    ///      target bps are skipped (~2.5k gas each) unless matured warming is still
    ///      earning the 1x placeholder, so oracles should batch them.
    function setMultipliers(address[] calldata accounts, uint16[] calldata bps) external nonReentrant {
        if (!isOracle[msg.sender]) revert NotOracle();
        if (accounts.length != bps.length) revert LengthMismatch();
        for (uint256 i = 0; i < accounts.length; ++i) {
            address account = accounts[i];
            if (bps[i] < MIN_MULTIPLIER_BPS || bps[i] > MAX_MULTIPLIER_BPS) revert MultiplierOutOfBounds();
            // Skip only when nothing needs settling: an unchanged multiplier is a no-op
            // unless matured warming is still earning the 1x placeholder (re-warm evasion).
            if (_bps(account) == bps[i] && (_warmingBalances[account] == 0 || _warmingDay[account] > _lastSweptDay)) {
                continue;
            }
            _updateUserRewards(account); // settle at the old weight before changing it
            uint256 staked = _stakedBalances[account];
            if (staked != 0) {
                _totalWeight += _weightOf(staked, bps[i]);
                _totalWeight -= _weightOf(staked, _bps(account));
            }
            _multiplierBps[account] = bps[i];
            emit MultiplierSet(account, bps[i]);
        }
    }

    function multiplierOf(address account) external view returns (uint256) {
        return _bps(account);
    }

    function totalWeight() external view returns (uint256) {
        return _totalWeight;
    }
}
