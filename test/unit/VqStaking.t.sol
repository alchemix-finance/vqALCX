// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test} from "@forge-std/Test.sol";
import {VqALCX} from "../../src/VqALCX.sol";
import {VqStaking} from "../../src/VqStaking.sol";
import {MockALCX, MockReward} from "../mocks/Mocks.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

contract VqStakingTest is Test {
    VqALCX public vault;
    VqStaking public staking;
    MockALCX public alcx;
    MockReward public rewardToken;

    address public governance = address(0xCAFE);
    address public alice = address(0x1111);
    address public bob = address(0x2222);
    address public delegate1 = address(0x3333);
    address public oracle = address(0x4444);

    uint256 constant RATE = 1000e18;
    uint256 constant CAPACITY = 1_000_000e18;

    function setUp() public {
        alcx = new MockALCX();
        rewardToken = new MockReward();
        vault = new VqALCX(address(alcx), governance, address(0));
        staking = new VqStaking(address(vault), address(rewardToken), governance);
        vm.prank(governance);
        staking.addOracle(oracle);

        vm.prank(governance);
        vault.setDepositBucketParams(RATE, CAPACITY);
        vm.prank(governance);
        vault.setWithdrawBucketParams(RATE, CAPACITY);

        alcx.mint(alice, 1_000_000e18);
        alcx.mint(bob, 1_000_000e18);

        vm.startPrank(alice);
        alcx.approve(address(vault), type(uint256).max);
        vault.approve(address(staking), type(uint256).max);
        vm.stopPrank();

        vm.startPrank(bob);
        alcx.approve(address(vault), type(uint256).max);
        vault.approve(address(staking), type(uint256).max);
        vm.stopPrank();

        rewardToken.mint(address(this), 1_000_000e18);
    }

    function _depositVqALCX(address user, uint256 amount) internal {
        vm.startPrank(user);
        vault.requestDeposit(amount);
        vm.warp(block.timestamp + (amount / RATE) + 1);
        vault.deposit(amount, user);
        vm.stopPrank();
    }

    function _season(address user) internal {
        vm.warp(block.timestamp + 2 days);
        vm.prank(user);
        staking.claimRewards();
    }

    function _setMultiplier(address account, uint16 bps) internal {
        address[] memory accounts = new address[](1);
        uint16[] memory bpsArr = new uint16[](1);
        accounts[0] = account;
        bpsArr[0] = bps;
        vm.prank(oracle);
        staking.setMultipliers(accounts, bpsArr);
    }

    // ------------------------------------------------------------------
    // Construction
    // ------------------------------------------------------------------

    function test_Construction() public view {
        assertEq(address(staking.vqALCX()), address(vault));
        assertEq(address(staking.rewardToken()), address(rewardToken));
        assertEq(address(staking.governance()), governance);
        assertTrue(staking.isOracle(oracle));
        assertFalse(staking.isOracle(alice));
        assertEq(staking.clock(), block.timestamp);
        // ERC-6372 canonical descriptor for a timestamp clock
        assertEq(staking.CLOCK_MODE(), "mode=timestamp");
    }

    function test_ConstructorRejectsStakedTokenAsRewardToken() public {
        vm.expectRevert(VqStaking.SameRewardToken.selector);
        new VqStaking(address(vault), address(vault), governance);
    }

    function test_ConstructorRejectsZeroGovernance() public {
        vm.expectRevert(VqStaking.ZeroAddress.selector);
        new VqStaking(address(vault), address(rewardToken), address(0));
    }

    function test_ConstructorRejectsZeroStakedToken() public {
        vm.expectRevert(VqStaking.ZeroAddress.selector);
        new VqStaking(address(0), address(rewardToken), oracle);
    }

    function test_ConstructorRejectsZeroRewardToken() public {
        vm.expectRevert(VqStaking.ZeroAddress.selector);
        new VqStaking(address(vault), address(0), oracle);
    }

    // ------------------------------------------------------------------
    // Staking
    // ------------------------------------------------------------------

    function test_Stake() public {
        _depositVqALCX(alice, 1000e18);

        vm.prank(alice);
        staking.stake(1000e18);

        assertEq(staking.stakedBalanceOf(alice), 1000e18);
        assertEq(staking.totalStaked(), 1000e18);
        assertEq(vault.balanceOf(address(staking)), 1000e18);
    }

    function test_Unstake() public {
        _depositVqALCX(alice, 1000e18);

        vm.startPrank(alice);
        staking.stake(1000e18);
        staking.unstake(500e18);
        vm.stopPrank();

        assertEq(staking.stakedBalanceOf(alice), 500e18);
        assertEq(vault.balanceOf(alice), 500e18);
    }

    function test_UnstakeInsufficientBalance() public {
        _depositVqALCX(alice, 1000e18);

        vm.startPrank(alice);
        staking.stake(500e18);
        vm.expectRevert(VqStaking.InsufficientBalance.selector);
        staking.unstake(501e18);
        vm.stopPrank();
    }

    // ------------------------------------------------------------------
    // Voting power (VotesExtended)
    // ------------------------------------------------------------------

    function test_StakeAutoSelfDelegates() public {
        _depositVqALCX(alice, 1000e18);

        vm.prank(alice);
        staking.stake(1000e18);

        // First stake defaults to self-delegation, votes are live
        assertEq(staking.delegates(alice), alice);
        assertEq(staking.getVotes(alice), 1000e18);
    }

    function test_DelegateSelf() public {
        _depositVqALCX(alice, 1000e18);

        vm.startPrank(alice);
        staking.stake(1000e18);
        staking.delegate(alice);
        vm.stopPrank();

        assertEq(staking.getVotes(alice), 1000e18);
    }

    function test_DelegateToOther() public {
        _depositVqALCX(alice, 1000e18);

        vm.startPrank(alice);
        staking.stake(1000e18);
        staking.delegate(delegate1);
        vm.stopPrank();

        assertEq(staking.getVotes(delegate1), 1000e18);
        assertEq(staking.getVotes(alice), 0);
    }

    function test_GetPastVotes() public {
        _depositVqALCX(alice, 1000e18);

        vm.startPrank(alice);
        staking.stake(1000e18);
        staking.delegate(alice);
        vm.stopPrank();

        uint256 snapshotTime = block.timestamp;
        vm.warp(block.timestamp + 100);

        assertEq(staking.getPastVotes(alice, snapshotTime), 1000e18);
    }

    function test_GetPastBalanceOf() public {
        _depositVqALCX(alice, 1000e18);

        vm.startPrank(alice);
        staking.stake(1000e18);
        vm.stopPrank();

        uint256 snapshotTime = block.timestamp;
        vm.warp(block.timestamp + 100);

        assertEq(staking.getPastBalanceOf(alice, snapshotTime), 1000e18);
    }

    function test_GetPastDelegate() public {
        _depositVqALCX(alice, 1000e18);

        vm.startPrank(alice);
        staking.stake(1000e18);
        staking.delegate(delegate1);
        vm.stopPrank();

        uint256 snapshotTime = block.timestamp;
        vm.warp(block.timestamp + 100);

        assertEq(staking.getPastDelegate(alice, snapshotTime), delegate1);
    }

    function test_CurrentTimeViews() public {
        _depositVqALCX(alice, 1000e18);
        _depositVqALCX(bob, 500e18);

        vm.prank(alice);
        staking.stake(1000e18);
        vm.prank(bob);
        staking.stake(500e18);
        vm.warp(block.timestamp + 100);

        vm.prank(alice);
        staking.unstake(400e18);

        assertEq(staking.balanceOf(alice), 600e18);
        assertEq(staking.balanceOf(bob), 500e18);
        assertEq(staking.getTotalSupply(), 1100e18);

        assertEq(staking.name(), vault.name());
        assertEq(staking.symbol(), vault.symbol());
        assertEq(staking.decimals(), vault.decimals());
    }

    // ------------------------------------------------------------------
    // Checkpoint on stake/unstake
    // ------------------------------------------------------------------

    function test_CheckpointOnStake() public {
        _depositVqALCX(alice, 1000e18);

        vm.prank(alice);
        staking.stake(1000e18);

        uint256 snapshotTime = block.timestamp;
        vm.warp(block.timestamp + 50);

        _depositVqALCX(alice, 500e18);
        vm.prank(alice);
        staking.stake(500e18);

        assertEq(staking.getPastBalanceOf(alice, snapshotTime), 1000e18);
        assertEq(staking.stakedBalanceOf(alice), 1500e18);
    }

    function test_CheckpointOnUnstake() public {
        _depositVqALCX(alice, 1000e18);

        vm.startPrank(alice);
        staking.stake(1000e18);
        vm.stopPrank();

        uint256 snapshotTime = block.timestamp;
        vm.warp(block.timestamp + 50);

        vm.prank(alice);
        staking.unstake(400e18);

        assertEq(staking.getPastBalanceOf(alice, snapshotTime), 1000e18);
        assertEq(staking.stakedBalanceOf(alice), 600e18);
    }

    // ------------------------------------------------------------------
    // Rewards — push-based, lazy accrual
    // ------------------------------------------------------------------

    function test_PushRewardsDetectedOnNextInteraction() public {
        _depositVqALCX(alice, 1000e18);
        _depositVqALCX(bob, 1000e18);

        vm.prank(alice);
        staking.stake(1000e18);

        vm.prank(bob);
        staking.stake(1000e18);

        _season(alice);
        _season(bob);

        // Push rewards: a plain transfer, no function call needed
        rewardToken.transfer(address(staking), 100e18);

        vm.prank(alice);
        staking.claimRewards();
        assertApproxEqAbs(rewardToken.balanceOf(alice), 50e18, 1);

        vm.prank(bob);
        staking.claimRewards();
        assertApproxEqAbs(rewardToken.balanceOf(bob), 50e18, 1);
    }

    function test_AccrueRewardsCallableByAnyone() public {
        _depositVqALCX(alice, 1000e18);

        vm.prank(alice);
        staking.stake(1000e18);
        _season(alice);

        // Push rewards
        rewardToken.transfer(address(staking), 100e18);

        // Anyone can accrue — updates global rewardPerShare
        address randomCaller = address(0x9999);
        vm.prank(randomCaller);
        staking.accrueRewards();

        assertGt(staking.rewardPerShare(), 0);

        vm.prank(alice);
        staking.claimRewards();
        assertApproxEqAbs(rewardToken.balanceOf(alice), 100e18, 1);
    }

    function test_RewardsAccrueBeforeStake() public {
        // Push rewards when nobody is staked — carried to the next staker
        rewardToken.transfer(address(staking), 100e18);

        _depositVqALCX(alice, 1000e18);

        vm.prank(alice);
        staking.stake(1000e18);

        // Nothing accrued yet at stake time
        assertEq(staking.earned(alice), 0);

        _season(alice);

        // Alice receives both the carried rewards and the new rewards
        rewardToken.transfer(address(staking), 50e18);

        vm.prank(alice);
        staking.claimRewards();
        assertApproxEqAbs(rewardToken.balanceOf(alice), 150e18, 1);
    }

    function test_RewardsDuringZeroStakeWindowCarryToNextStaker() public {
        _depositVqALCX(alice, 1000e18);

        vm.prank(alice);
        staking.stake(1000e18);
        _season(alice);

        vm.prank(alice);
        staking.unstake(1000e18);

        rewardToken.transfer(address(staking), 700e18);

        _depositVqALCX(bob, 500e18);

        vm.prank(bob);
        staking.stake(500e18);
        _season(bob);

        vm.prank(bob);
        staking.claimRewards();
        assertApproxEqAbs(rewardToken.balanceOf(bob), 700e18, 1);
    }

    function test_RewardsProportionalToStake() public {
        _depositVqALCX(alice, 3000e18);
        _depositVqALCX(bob, 1000e18);

        vm.prank(alice);
        staking.stake(3000e18);

        vm.prank(bob);
        staking.stake(1000e18);

        _season(alice);
        _season(bob);

        // Push 400 reward tokens — Alice should get 75%, Bob 25%
        rewardToken.transfer(address(staking), 400e18);

        vm.prank(alice);
        staking.claimRewards();
        assertApproxEqAbs(rewardToken.balanceOf(alice), 300e18, 1);

        vm.prank(bob);
        staking.claimRewards();
        assertApproxEqAbs(rewardToken.balanceOf(bob), 100e18, 1);
    }

    // ------------------------------------------------------------------
    // Reward multipliers (participation oracle)
    // ------------------------------------------------------------------

    function test_MultiplierBoostsShare() public {
        _depositVqALCX(alice, 1000e18);
        _depositVqALCX(bob, 1000e18);

        vm.prank(alice);
        staking.stake(1000e18);
        vm.prank(bob);
        staking.stake(1000e18);
        _season(alice);
        _season(bob);

        _setMultiplier(alice, 20_000);

        rewardToken.transfer(address(staking), 300e18);

        vm.prank(alice);
        staking.claimRewards();
        assertEq(rewardToken.balanceOf(alice), 200e18, "boosted account gets 2x share");

        vm.prank(bob);
        staking.claimRewards();
        assertEq(rewardToken.balanceOf(bob), 100e18, "unboosted account gets 1x share");
    }

    function test_MultiplierBelowOneReducesShare() public {
        _depositVqALCX(alice, 1000e18);
        _depositVqALCX(bob, 1000e18);

        vm.prank(alice);
        staking.stake(1000e18);
        vm.prank(bob);
        staking.stake(1000e18);
        _season(alice);
        _season(bob);

        _setMultiplier(bob, 5_000);

        rewardToken.transfer(address(staking), 300e18);

        vm.prank(alice);
        staking.claimRewards();
        assertEq(rewardToken.balanceOf(alice), 200e18, "unboosted account gets 2x share");

        vm.prank(bob);
        staking.claimRewards();
        assertEq(rewardToken.balanceOf(bob), 100e18, "demoted account gets half share");
    }

    function test_MultiplierChangeSettlesAtOldWeightFirst() public {
        _depositVqALCX(alice, 1000e18);
        _depositVqALCX(bob, 1000e18);

        vm.prank(alice);
        staking.stake(1000e18);
        vm.prank(bob);
        staking.stake(1000e18);
        _season(alice);
        _season(bob);

        rewardToken.transfer(address(staking), 100e18);

        _setMultiplier(alice, 20_000);

        rewardToken.transfer(address(staking), 300e18);

        vm.prank(alice);
        staking.claimRewards();
        assertEq(rewardToken.balanceOf(alice), 250e18, "pre-change donation split 1:1, post-change 2:1");

        vm.prank(bob);
        staking.claimRewards();
        assertEq(rewardToken.balanceOf(bob), 150e18);
    }

    function test_MultiplierAppliesFromFirstSettleAfterMaturity() public {
        _depositVqALCX(alice, 1000e18);
        _depositVqALCX(bob, 1000e18);

        vm.prank(bob);
        staking.stake(1000e18);
        _season(bob);

        _setMultiplier(alice, 20_000);

        vm.prank(alice);
        staking.stake(1000e18);

        // During warm-up: nothing (distribution base excludes alice).
        rewardToken.transfer(address(staking), 100e18);
        vm.prank(bob);
        staking.claimRewards();
        assertApproxEqAbs(rewardToken.balanceOf(bob), 100e18, 1);

        // Maturity passed: alice's warming counts at 10_000 until she settles.
        vm.warp(block.timestamp + 2 days);
        staking.accrueRewards();
        rewardToken.transfer(address(staking), 300e18);
        vm.prank(alice);
        staking.claimRewards();
        assertApproxEqAbs(rewardToken.balanceOf(alice), 150e18, 1, "matured warming earns at 1x, not 2x");

        // After settling, the boost applies.
        rewardToken.transfer(address(staking), 300e18);
        vm.prank(alice);
        staking.claimRewards();
        vm.prank(bob);
        staking.claimRewards();
        assertApproxEqAbs(rewardToken.balanceOf(alice), 350e18, 1, "boost applies once seasoned");
        // 700 donated total: alice 0+150+200, bob 100+150+100
        assertApproxEqAbs(rewardToken.balanceOf(bob), 350e18, 1);
    }

    function test_TotalWeightTracksStakeUnstakeAndMultipliers() public {
        _depositVqALCX(alice, 2000e18);
        _depositVqALCX(bob, 2000e18);

        vm.prank(alice);
        staking.stake(1000e18);
        vm.prank(bob);
        staking.stake(1000e18);
        _season(alice);
        _season(bob);

        _setMultiplier(alice, 20_000);
        assertEq(staking.totalWeight(), 3000e18, "1000@2x + 1000@1x");

        vm.prank(bob);
        staking.unstake(400e18);
        assertEq(staking.totalWeight(), 2600e18, "2000 + 600 after unstake");

        vm.prank(alice);
        staking.stake(500e18);
        assertEq(staking.totalWeight(), 2600e18, "warming is unweighted");

        vm.warp(block.timestamp + 2 days);
        staking.accrueRewards();
        assertEq(staking.totalWeight(), 3100e18, "matured warming joins at 1x");

        vm.prank(alice);
        staking.claimRewards();
        assertEq(staking.totalWeight(), 3600e18, "settled warming upgrades to multiplier");

        assertEq(staking.multiplierOf(alice), 20_000);
        assertEq(staking.multiplierOf(bob), 10_000, "unset accounts earn at 1x");
    }

    function test_SetMultipliersReverts() public {
        address[] memory accounts = new address[](1);
        uint16[] memory bps = new uint16[](1);
        accounts[0] = alice;

        vm.prank(alice);
        bps[0] = 10_000;
        vm.expectRevert(VqStaking.NotOracle.selector);
        staking.setMultipliers(accounts, bps);

        vm.prank(oracle);
        bps[0] = 4_999;
        vm.expectRevert(VqStaking.MultiplierOutOfBounds.selector);
        staking.setMultipliers(accounts, bps);

        vm.prank(oracle);
        bps[0] = 20_001;
        vm.expectRevert(VqStaking.MultiplierOutOfBounds.selector);
        staking.setMultipliers(accounts, bps);

        vm.prank(oracle);
        uint16[] memory twoBps = new uint16[](2);
        vm.expectRevert(VqStaking.LengthMismatch.selector);
        staking.setMultipliers(accounts, twoBps);
    }

    function test_SetMultipliersOnUnstakedAccount() public {
        _setMultiplier(bob, 7_500);
        assertEq(staking.multiplierOf(bob), 7_500);

        // Explicit 10_000 is representable and distinct from unset (0).
        _setMultiplier(bob, 10_000);
        assertEq(staking.multiplierOf(bob), 10_000);
    }

    function test_UnchangedMultiplierIsSkipped() public {
        _depositVqALCX(alice, 1000e18);
        vm.prank(alice);
        staking.stake(1000e18);
        _season(alice);

        _setMultiplier(alice, 20_000);
        uint256 weightBefore = staking.totalWeight();

        address[] memory accounts = new address[](1);
        uint16[] memory bps = new uint16[](1);
        accounts[0] = alice;
        bps[0] = 20_000;

        vm.recordLogs();
        vm.prank(oracle);
        staking.setMultipliers(accounts, bps);

        assertEq(vm.getRecordedLogs().length, 0, "unchanged multiplier emits nothing");
        assertEq(staking.totalWeight(), weightBefore, "denominator untouched");
        assertEq(staking.multiplierOf(alice), 20_000);
    }

    /// @dev A penalized account used to reset its weight to 1x by unstaking and
    ///      re-staking (same balance, same votes) and waiting out the warm-up: it
    ///      never settled, so the matured batch earned the 1x placeholder. An
    ///      unchanged oracle push now settles it at its real multiplier.
    function test_ReWarmedPenalizedStakerDoesNotEarnAtOneX() public {
        _depositVqALCX(alice, 1000e18);
        _depositVqALCX(bob, 9000e18);

        vm.prank(alice);
        staking.stake(1000e18);
        vm.prank(bob);
        staking.stake(9000e18);
        _season(alice);
        _season(bob);

        _setMultiplier(alice, 5_000);
        assertEq(staking.totalWeight(), 9_500e18, "500 + 9000");

        // one-tx churn: balance and voting power unchanged, fresh warm-up
        vm.startPrank(alice);
        staking.unstake(1000e18);
        staking.stake(1000e18);
        vm.stopPrank();
        assertEq(staking.stakedBalanceOf(alice), 1000e18);
        assertEq(staking.balanceOf(alice), 1000e18);

        vm.warp(block.timestamp + 2 days);
        staking.accrueRewards();
        assertEq(staking.totalWeight(), 10_000e18, "matured batch joins at 1x until settled");

        _setMultiplier(alice, 5_000); // routine oracle push, unchanged value
        assertEq(staking.totalWeight(), 9_500e18, "push settles the batch to 0.5x");

        rewardToken.transfer(address(staking), 1000e18);
        vm.prank(alice);
        staking.claimRewards();
        vm.prank(bob);
        staking.claimRewards();
        assertApproxEqAbs(rewardToken.balanceOf(alice), 52.63e18, 0.01e18, "5.26%, not 10%");
        assertApproxEqAbs(rewardToken.balanceOf(bob), 947.37e18, 0.01e18, "rest goes to the 1x staker");
    }

    /// @dev Settlement is permissionless and only credits: a third party can apply
    ///      an account's multiplier to its matured warming without touching balance
    ///      or voting power.
    function test_AnyoneCanSettleMaturedAccount() public {
        _depositVqALCX(alice, 1000e18);
        vm.prank(alice);
        staking.stake(1000e18);
        _season(alice);
        _setMultiplier(alice, 5_000);

        vm.startPrank(alice);
        staking.unstake(1000e18);
        staking.stake(1000e18);
        vm.stopPrank();
        vm.warp(block.timestamp + 2 days);
        staking.accrueRewards();
        assertEq(staking.totalWeight(), 1000e18, "warming joined at the 1x placeholder");

        vm.prank(bob); // unrelated third party; alice never acts again
        staking.settle(alice);
        assertEq(staking.totalWeight(), 500e18, "settled to her real multiplier");
        assertEq(staking.stakedBalanceOf(alice), 1000e18, "balance untouched");
        assertEq(staking.balanceOf(alice), 1000e18, "voting power untouched");
    }

    // ------------------------------------------------------------------
    // Oracle permission map (governance-managed enlist/remove)
    // ------------------------------------------------------------------

    function test_DaoEnlistsOracle() public {
        address newOracle = address(0x5555);
        assertFalse(staking.isOracle(newOracle));

        vm.prank(governance);
        staking.addOracle(newOracle);
        assertTrue(staking.isOracle(newOracle));

        // Behavioral: the enlisted oracle can now set multipliers.
        address[] memory accounts = new address[](1);
        uint16[] memory bps = new uint16[](1);
        accounts[0] = alice;
        bps[0] = 20_000;
        vm.prank(newOracle);
        staking.setMultipliers(accounts, bps);
        assertEq(staking.multiplierOf(alice), 20_000);
    }

    function test_DaoRemovesCompromisedOracle() public {
        _setMultiplier(alice, 20_000);
        assertEq(staking.multiplierOf(alice), 20_000);

        vm.prank(governance);
        staking.removeOracle(oracle);
        assertFalse(staking.isOracle(oracle));

        // The removed oracle can no longer set multipliers.
        address[] memory accounts = new address[](1);
        uint16[] memory bps = new uint16[](1);
        accounts[0] = alice;
        bps[0] = 5_000;
        vm.prank(oracle);
        vm.expectRevert(VqStaking.NotOracle.selector);
        staking.setMultipliers(accounts, bps);

        // Values it set before removal persist until another (re-enlisted or new) oracle changes them.
        assertEq(staking.multiplierOf(alice), 20_000);
    }

    function test_OnlyGovernanceManagesOracles() public {
        vm.prank(alice);
        vm.expectRevert(VqStaking.NotGovernance.selector);
        staking.addOracle(address(0x5555));

        // Even an enlisted oracle cannot manage the map.
        vm.prank(oracle);
        vm.expectRevert(VqStaking.NotGovernance.selector);
        staking.addOracle(address(0x5555));

        vm.prank(oracle);
        vm.expectRevert(VqStaking.NotGovernance.selector);
        staking.removeOracle(oracle);
    }

    function test_OracleManagementReverts() public {
        vm.prank(governance);
        vm.expectRevert(VqStaking.ZeroAddress.selector);
        staking.addOracle(address(0));

        vm.prank(governance);
        vm.expectRevert(VqStaking.AlreadyOracle.selector);
        staking.addOracle(oracle);

        vm.prank(governance);
        vm.expectRevert(VqStaking.NotOracle.selector);
        staking.removeOracle(address(0x5555));
    }

    function test_MultipleOraclesCanSetMultipliers() public {
        address oracle2 = address(0x5555);
        vm.prank(governance);
        staking.addOracle(oracle2);

        _setMultiplier(alice, 20_000);

        address[] memory accounts = new address[](1);
        uint16[] memory bps = new uint16[](1);
        accounts[0] = alice;
        bps[0] = 5_000;
        vm.prank(oracle2);
        staking.setMultipliers(accounts, bps);
        assertEq(staking.multiplierOf(alice), 5_000, "second oracle overrides the first");
    }

    // ------------------------------------------------------------------
    // Reward warm-up (anti-JIT-sniping): new stakes earn nothing for
    // REWARD_WARMUP; unstake stays instant.
    // ------------------------------------------------------------------

    function test_NewStakeEarnsNothingDuringWarmup() public {
        _depositVqALCX(alice, 1000e18);

        vm.prank(alice);
        staking.stake(1000e18);

        // Donation during the warm-up goes to nobody (distribution base is 0).
        rewardToken.transfer(address(staking), 100e18);
        vm.prank(alice);
        staking.claimRewards();
        assertEq(staking.earned(alice), 0, "warming stake earns nothing");
    }

    function test_PassiveStakerEarnsFromMaturityWithoutTouching() public {
        _depositVqALCX(alice, 1000e18);
        _depositVqALCX(bob, 1000e18);

        vm.prank(alice);
        staking.stake(1000e18);
        vm.prank(bob);
        staking.stake(1000e18);

        _season(bob);

        rewardToken.transfer(address(staking), 300e18);
        vm.prank(bob);
        staking.claimRewards();
        assertApproxEqAbs(rewardToken.balanceOf(bob), 150e18, 1);

        vm.warp(block.timestamp + 90 days);
        rewardToken.transfer(address(staking), 100e18);
        vm.prank(alice);
        staking.claimRewards();
        assertApproxEqAbs(rewardToken.balanceOf(alice), 200e18, 1);
        assertApproxEqAbs(rewardToken.balanceOf(bob), 150e18, 1);
    }

    function test_WarmingStakeExcludedFromDistributionsBeforeMaturity() public {
        _depositVqALCX(alice, 1000e18);
        _depositVqALCX(bob, 1000e18);

        vm.prank(bob);
        staking.stake(1000e18);
        _season(bob);

        rewardToken.transfer(address(staking), 100e18);
        vm.prank(alice);
        staking.stake(1000e18);
        vm.prank(bob);
        staking.claimRewards();
        assertApproxEqAbs(rewardToken.balanceOf(bob), 100e18, 1);

        vm.warp(block.timestamp + 2 days);
        rewardToken.transfer(address(staking), 100e18);
        vm.prank(alice);
        staking.claimRewards();
        assertApproxEqAbs(rewardToken.balanceOf(alice), 0, 1);
        assertApproxEqAbs(staking.earned(bob), 100e18, 1);
    }

    function test_TopUpRebucketsAndUnstakeDrainsMaturityBucket() public {
        _depositVqALCX(alice, 2000e18);

        vm.prank(alice);
        staking.stake(1000e18);
        vm.warp(block.timestamp + 1 days);
        vm.prank(alice);
        staking.stake(1000e18);

        vm.prank(alice);
        staking.unstake(500e18);

        assertEq(staking.totalStaked(), 1500e18);

        vm.warp(block.timestamp + 2 days);
        staking.accrueRewards();
        rewardToken.transfer(address(staking), 150e18);
        vm.prank(alice);
        staking.claimRewards();
        assertApproxEqAbs(rewardToken.balanceOf(alice), 150e18, 1);
    }

    function test_DeferredAccrualJitStakeCapturesNothing() public {
        _depositVqALCX(alice, 1000e18);
        _depositVqALCX(bob, 1000e18);

        vm.prank(bob);
        staking.stake(1000e18);
        _season(bob);

        vm.warp(((block.timestamp / 1 days) + 1) * 1 days);
        vm.prank(alice);
        staking.stake(1000e18);
        rewardToken.transfer(address(staking), 100e18);

        vm.warp(block.timestamp + 1 days);
        vm.prank(alice);
        staking.claimRewards();
        assertEq(rewardToken.balanceOf(alice), 0);

        vm.prank(bob);
        staking.claimRewards();
        assertApproxEqAbs(rewardToken.balanceOf(bob), 100e18, 1);
    }

    function test_SweepCatchUpChunkedMatchesSingleSweep() public {
        _depositVqALCX(alice, 1000e18);

        vm.prank(alice);
        staking.stake(1000e18);

        vm.warp(block.timestamp + 1500 days);
        rewardToken.transfer(address(staking), 100e18);

        for (uint256 i = 0; i < 15; ++i) {
            staking.accrueRewards();
        }

        vm.prank(alice);
        staking.claimRewards();
        assertApproxEqAbs(rewardToken.balanceOf(alice), 100e18, 1);
    }

    function test_UnstakeIsInstantDuringWarmup() public {
        _depositVqALCX(alice, 1000e18);

        vm.prank(alice);
        staking.stake(1000e18);

        // No lockup: full unstake immediately after staking.
        vm.prank(alice);
        staking.unstake(1000e18);
        assertEq(vault.balanceOf(alice), 1000e18);
        assertEq(staking.stakedBalanceOf(alice), 0);
        assertEq(staking.getVotes(alice), 0);
    }

    // ------------------------------------------------------------------
    // Non-rebalancing invariant check
    // ------------------------------------------------------------------

    function test_VqALCXBalanceDoesNotChangeOnStake() public {
        _depositVqALCX(alice, 1000e18);

        uint256 balanceBefore = vault.balanceOf(alice);

        vm.prank(alice);
        staking.stake(500e18);

        assertEq(vault.balanceOf(alice), balanceBefore - 500e18);
    }

    // ------------------------------------------------------------------
    // INV-T-9: sum of staked balances = vqALCX held by staking contract
    // ------------------------------------------------------------------

    function test_StakingAccountingInvariant() public {
        _depositVqALCX(alice, 1000e18);
        _depositVqALCX(bob, 2000e18);

        vm.prank(alice);
        staking.stake(800e18);

        vm.prank(bob);
        staking.stake(1500e18);

        vm.prank(alice);
        staking.unstake(300e18);

        uint256 totalStaked = staking.totalStaked();
        uint256 heldByStaking = vault.balanceOf(address(staking));
        assertEq(totalStaked, heldByStaking, "INV-T-9: staked sum != held vqALCX");

        assertEq(staking.stakedBalanceOf(alice), 500e18);
        assertEq(staking.stakedBalanceOf(bob), 1500e18);
        assertEq(totalStaked, 2000e18);
    }

    // ------------------------------------------------------------------
    // Delegate checkpoint consistency
    // ------------------------------------------------------------------

    function test_DelegateCheckpointConsistency() public {
        _depositVqALCX(alice, 1000e18);
        _depositVqALCX(bob, 500e18);

        vm.startPrank(alice);
        staking.stake(1000e18);
        staking.delegate(alice);
        vm.stopPrank();

        vm.startPrank(bob);
        staking.stake(500e18);
        staking.delegate(bob);
        vm.stopPrank();

        assertEq(staking.getVotes(alice), 1000e18);
        assertEq(staking.getVotes(bob), 500e18);

        uint256 snap = block.timestamp;
        vm.warp(block.timestamp + 50);

        assertEq(staking.getPastBalanceOf(alice, snap), 1000e18);
        assertEq(staking.getPastVotes(alice, snap), 1000e18);
    }

    // ------------------------------------------------------------------
    // Donor-notified donations: notifyDonation() sweeps maturity buckets
    // before distributing the delta, so a donation reaches batches that
    // matured before it landed. Plain transfers keep the lazy default.
    // ------------------------------------------------------------------

    function test_NotifyDonationReachesMaturedBatch() public {
        _depositVqALCX(alice, 1000e18);
        _depositVqALCX(bob, 1000e18);

        vm.prank(bob);
        staking.stake(1000e18);
        _season(bob); // bob seasoned, sweep current
        vm.prank(alice);
        staking.stake(1000e18);

        // alice's maturity bucket passes while nobody accrues (lazy default)
        vm.warp(block.timestamp + 2 days);
        rewardToken.transfer(address(staking), 100e18);
        staking.notifyDonation(); // donor notifies: sweep first, then distribute

        vm.prank(alice);
        staking.claimRewards();
        vm.prank(bob);
        staking.claimRewards();
        assertApproxEqAbs(rewardToken.balanceOf(alice), 50e18, 1, "matured batch earns its share");
        assertApproxEqAbs(rewardToken.balanceOf(bob), 50e18, 1);
    }

    function test_NotifyDonationDuringWarmupExcludesWarmingBatch() public {
        _depositVqALCX(alice, 1000e18);
        _depositVqALCX(bob, 1000e18);

        vm.prank(bob);
        staking.stake(1000e18);
        _season(bob);
        vm.prank(alice);
        staking.stake(1000e18);

        // donation lands while alice is still warming; the donor notifies in
        // the same block: the sweep admits only already-matured buckets, so
        // the warming batch captures nothing (anti-JIT preserved)
        rewardToken.transfer(address(staking), 100e18);
        staking.notifyDonation();

        vm.prank(alice);
        staking.claimRewards();
        assertEq(rewardToken.balanceOf(alice), 0, "warming batch earns nothing");

        vm.prank(bob);
        staking.claimRewards();
        assertApproxEqAbs(rewardToken.balanceOf(bob), 100e18, 1);
    }

    // ------------------------------------------------------------------
    // Non-monotonic reward tokens: a balance that shrinks without a matching
    // claim (negative rebase, sender-side fee) resyncs the ledger instead of
    // panicking every staking op.
    // ------------------------------------------------------------------

    function _stakingWith(address rewardToken_) internal returns (VqStaking s) {
        s = new VqStaking(address(vault), rewardToken_, governance);
        vm.startPrank(alice);
        vault.approve(address(s), type(uint256).max);
        vm.stopPrank();
        vm.startPrank(bob);
        vault.approve(address(s), type(uint256).max);
        vm.stopPrank();
    }

    function _depositAndStakeOn(VqStaking s, address user, uint256 amount) internal {
        _depositVqALCX(user, amount);
        vm.prank(user);
        s.stake(amount);
        vm.warp(block.timestamp + 2 days); // season
    }

    function test_RebaseDownRewardTokenResyncsLedgerKeepsUnstakeLive() public {
        RebasingReward token = new RebasingReward();
        VqStaking s = _stakingWith(address(token));
        token.mint(address(this), 200e18);
        _depositAndStakeOn(s, alice, 1000e18);

        token.transfer(address(s), 100e18);
        s.notifyDonation();
        assertEq(s.lastRewardBalance(), 100e18);

        token.rebaseDown(address(s), 40e18); // balance 60e18 < ledger 100e18

        vm.prank(alice);
        s.unstake(1000e18); // previously Panic(0x11) — principal frozen
        assertEq(vault.balanceOf(alice), 1000e18);
        assertEq(s.lastRewardBalance(), 60e18, "ledger resyncs to the real balance");
        assertEq(token.balanceOf(address(s)), 60e18);
    }

    function test_RewardBalanceRecoveryIsRestorationNotDonation() public {
        RebasingReward token = new RebasingReward();
        VqStaking s = _stakingWith(address(token));
        token.mint(address(this), 300e18);
        _depositAndStakeOn(s, alice, 1000e18);
        _depositAndStakeOn(s, bob, 1000e18);

        token.transfer(address(s), 100e18);
        s.notifyDonation(); // 50e18 fair share each
        assertEq(s.lastRewardBalance(), 100e18);

        token.rebaseDown(address(s), 40e18); // balance 60e18 < ledger 100e18: resync
        token.mint(address(s), 40e18); // balance resurfaces (rebase recovery / fee refund)
        s.notifyDonation(); // restored, not re-distributed

        vm.prank(alice);
        s.claimRewards();
        assertEq(token.balanceOf(alice), 50e18, "no phantom share above fair");

        vm.prank(bob);
        s.claimRewards(); // previously reverted ERC20InsufficientBalance
        assertEq(token.balanceOf(bob), 50e18);
        assertEq(token.balanceOf(address(s)), 0);
    }

    function test_ClaimKeepsLedgerOnRealBalanceNoRemainderRedistribution() public {
        RebasingReward token = new RebasingReward();
        VqStaking s = _stakingWith(address(token));
        token.mint(address(this), 3000e18);
        _depositAndStakeOn(s, alice, 1000e18);

        token.transfer(address(s), 1000e18);
        s.notifyDonation(); // alice's entitlement: 1000e18

        token.rebaseDown(address(s), 900e18); // balance 100e18 < entitlement
        vm.prank(alice);
        s.unstake(1000e18); // weight 0; entitlement stays banked

        token.transfer(address(s), 2000e18); // donor tops up
        vm.prank(alice);
        s.claimRewards(); // pays the full 1000e18 entitlement from the topped-up pot

        _depositAndStakeOn(s, bob, 1000e18);
        s.accrueRewards();
        // the pre-shrink remainder must not re-enter as fresh rewards
        assertEq(s.earned(bob), 0);
        assertEq(s.lastRewardBalance(), token.balanceOf(address(s)), "ledger stays on the real balance");
    }

    function test_SenderFeeRewardTokenOneClaimKeepsStakingLive() public {
        BurnOnSendReward token = new BurnOnSendReward();
        VqStaking s = _stakingWith(address(token));
        token.mint(address(this), 400e18);
        _depositAndStakeOn(s, alice, 1000e18);
        _depositAndStakeOn(s, bob, 1000e18);

        token.transfer(address(s), 200e18); // arrives in full; the donor paid the fee
        s.notifyDonation();
        assertEq(s.lastRewardBalance(), 200e18);

        vm.prank(alice);
        s.claimRewards(); // token pays 100e18 and burns a 1e18 fee from the contract

        assertEq(token.balanceOf(alice), 100e18);
        assertEq(token.balanceOf(address(s)), 99e18); // 200 paid-100 fee-1

        vm.prank(bob);
        s.unstake(1000e18); // previously Panic(0x11): balance 99 < ledger 100
        assertEq(vault.balanceOf(bob), 1000e18);
        assertEq(s.lastRewardBalance(), 99e18, "ledger resyncs to the real balance");
    }

    function test_HookedRewardTokenReentryIntoAccrualEntriesFailsClosed() public {
        HookedReward token = new HookedReward();
        VqStaking s = _stakingWith(address(token));
        token.setTarget(s);
        token.mint(address(this), 400e18);
        _depositAndStakeOn(s, alice, 1000e18);
        _depositAndStakeOn(s, bob, 1000e18);

        token.transfer(address(s), 200e18);
        s.notifyDonation();

        // the token reenters notifyDonation() before debiting the claim payout:
        // the guard fails the claim closed — no phantom donation is booked
        token.setReenter(true);
        vm.prank(alice);
        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        s.claimRewards();

        token.setReenter(false);
        vm.prank(alice);
        s.claimRewards(); // completes: the payout is not double-booked
        assertEq(token.balanceOf(alice), 100e18);
        assertEq(s.lastRewardBalance(), 100e18);
        assertEq(token.balanceOf(address(s)), 100e18);

        vm.prank(bob);
        s.unstake(1000e18);
        assertEq(vault.balanceOf(bob), 1000e18);
    }

    // ------------------------------------------------------------------
    // Reward weight is independent of voting power (INV-R-3)
    // ------------------------------------------------------------------

    function test_MultiplierDoesNotAffectVotingPower() public {
        _depositVqALCX(alice, 1000e18);
        _depositVqALCX(bob, 1000e18);

        vm.prank(alice);
        staking.stake(1000e18);
        vm.prank(bob);
        staking.stake(1000e18);
        _season(alice);
        _season(bob);

        uint256 snapshot = block.timestamp;
        _setMultiplier(alice, 20_000);

        assertEq(staking.totalWeight(), 3000e18, "multiplier changes reward weight");
        assertEq(staking.balanceOf(alice), 1000e18, "balanceOf is voting units");
        assertEq(staking.getVotes(alice), 1000e18, "voting power unchanged");

        vm.warp(block.timestamp + 1);
        assertEq(staking.getPastBalanceOf(alice, snapshot), 1000e18);
        assertEq(staking.getPastVotes(alice, snapshot), 1000e18);
    }

    function test_StakeZeroReverts() public {
        vm.prank(alice);
        vm.expectRevert(VqStaking.ZeroAmount.selector);
        staking.stake(0);
    }

    function test_UnstakeZeroReverts() public {
        vm.prank(alice);
        vm.expectRevert(VqStaking.ZeroAmount.selector);
        staking.unstake(0);
    }

    function test_ZeroRewardClaimIsNoOp() public {
        _depositVqALCX(alice, 1000e18);
        vm.prank(alice);
        staking.stake(1000e18);

        vm.prank(alice);
        staking.claimRewards(); // warm-up, no donations: nothing accrued

        assertEq(staking.accruedRewards(alice), 0);
        assertEq(staking.earned(alice), 0);
        assertEq(staking.stakedBalanceOf(alice), 1000e18);
    }
}

// balanceOf can shrink with no transfer (negative rebase, stETH-style).
contract RebasingReward is ERC20 {
    constructor() ERC20("RebaseReward", "RRWD") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function rebaseDown(address holder, uint256 amount) external {
        _burn(holder, amount);
    }
}

// The sender pays value + 1% fee on top of every transfer.
contract BurnOnSendReward is ERC20 {
    constructor() ERC20("FeeReward", "FRWD") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function _update(address from, address to, uint256 value) internal virtual override {
        if (from == address(0) || to == address(0)) {
            super._update(from, to, value);
            return;
        }
        super._update(from, address(0), value / 100);
        super._update(from, to, value);
    }
}

// Fires a pre-debit hook that reenters the staking accrual (ERC-777 tokensToSend-style).
contract HookedReward is ERC20 {
    VqStaking public target;
    bool public reenter;

    constructor() ERC20("HookReward", "HRWD") {}

    function setTarget(VqStaking t) external {
        target = t;
    }

    function setReenter(bool r) external {
        reenter = r;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function transfer(address to, uint256 value) public override returns (bool) {
        if (reenter) {
            target.notifyDonation();
        }
        return super.transfer(to, value);
    }
}
