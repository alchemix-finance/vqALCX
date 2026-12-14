// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test} from "@forge-std/Test.sol";
import {VqALCX} from "../../src/VqALCX.sol";
import {MockALCX} from "../mocks/Mocks.sol";
import {IERC20Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";

contract VqALCXTest is Test {
    VqALCX public vault;
    MockALCX public alcx;

    address public governance = address(0xCAFE);
    address public auctioneer = address(0xBEEF);
    address public alice = address(0x1111);
    address public bob = address(0x2222);

    uint256 constant RATE = 100e18; // 100 ALCX per second
    uint256 constant CAPACITY = 10_000e18; // 10,000 ALCX max pending

    function setUp() public {
        alcx = new MockALCX();
        vault = new VqALCX(address(alcx), governance, auctioneer);

        vm.prank(governance);
        vault.setDepositBucketParams(RATE, CAPACITY);

        vm.prank(governance);
        vault.setWithdrawBucketParams(RATE, CAPACITY);

        alcx.mint(alice, 100_000e18);
        alcx.mint(bob, 100_000e18);

        vm.startPrank(alice);
        alcx.approve(address(vault), type(uint256).max);
        vm.stopPrank();

        vm.startPrank(bob);
        alcx.approve(address(vault), type(uint256).max);
        vm.stopPrank();
    }

    // ------------------------------------------------------------------
    // Construction & setup
    // ------------------------------------------------------------------

    function test_Construction() public view {
        assertEq(vault.name(), "veQueue ALCX");
        assertEq(vault.symbol(), "vqALCX");
        assertEq(vault.asset(), address(alcx));
        assertEq(vault.governanceAddress(), governance);
        assertEq(vault.authorizedAuctioneer(), auctioneer);
        assertEq(vault.decimals(), 18);
    }

    function test_RevertZeroAsset() public {
        vm.expectRevert(VqALCX.ZeroAddress.selector);
        new VqALCX(address(0), governance, auctioneer);
    }

    // ------------------------------------------------------------------
    // Queue: request deposit
    // ------------------------------------------------------------------

    function test_RequestDeposit() public {
        uint256 balanceBefore = alcx.balanceOf(alice);
        vm.prank(alice);
        uint256 requestId = vault.requestDeposit(1000e18);

        assertEq(requestId, 0);
        assertEq(vault.depositQueueDepth(), 1000e18);
        assertEq(alcx.balanceOf(alice), balanceBefore - 1000e18);
        assertEq(alcx.balanceOf(address(vault)), 1000e18);

        VqALCX.Request memory req = vault.getDepositRequest(0);
        assertEq(req.owner, alice);
        assertEq(req.amount, 1000e18);
        assertEq(req.filled, 0);
        assertEq(req.claimed, 0);
        assertFalse(req.cancelled);
    }

    function test_RequestDepositCapacityExceeded() public {
        vm.prank(alice);
        vm.expectRevert(VqALCX.CapacityExceeded.selector);
        vault.requestDeposit(CAPACITY + 1);
    }

    function test_RequestDepositRequiresAlcxBalance() public {
        address poor = address(0x5555);
        vm.prank(poor);
        vm.expectRevert();
        vault.requestDeposit(100e18);
    }

    function test_RequestDepositRejectsZero() public {
        vm.prank(alice);
        vm.expectRevert(VqALCX.ZeroAmount.selector);
        vault.requestDeposit(0);
    }

    // ------------------------------------------------------------------
    // Queue: lazy drip fulfillment
    // ------------------------------------------------------------------

    function test_LazyDripFulfillment() public {
        vm.prank(alice);
        vault.requestDeposit(1000e18);

        // Warp forward enough time: 1000 / 100 = 10 seconds
        vm.warp(block.timestamp + 11);

        vault.drip();

        VqALCX.Request memory req = vault.getDepositRequest(0);
        assertEq(req.filled, 1000e18);
        assertEq(vault.depositQueueDepth(), 0);
    }

    function test_LazyDripPartial() public {
        vm.prank(alice);
        vault.requestDeposit(1000e18);

        // Warp only 5 seconds: 5 * 100 = 500 fulfillable out of 1000
        vm.warp(block.timestamp + 5);

        vault.drip();

        VqALCX.Request memory req = vault.getDepositRequest(0);
        assertEq(req.filled, 500e18);
        assertEq(vault.depositQueueDepth(), 500e18);

        vm.warp(block.timestamp + 5);
        vault.drip();

        req = vault.getDepositRequest(0);
        assertEq(req.filled, 1000e18);
        assertEq(vault.depositQueueDepth(), 0);
    }

    function test_PartialDripFillIsClaimable() public {
        vm.prank(alice);
        vault.requestDeposit(1000e18);

        vm.warp(block.timestamp + 5);
        vault.drip();

        vm.prank(alice);
        assertEq(vault.maxDeposit(alice), 500e18);

        vm.prank(alice);
        vault.deposit(500e18, alice);
        assertEq(vault.balanceOf(alice), 500e18);

        vm.prank(alice);
        vm.expectRevert(VqALCX.RequestNotFulfillable.selector);
        vault.deposit(1, alice);
    }

    // ------------------------------------------------------------------
    // Deposit after drip
    // ------------------------------------------------------------------

    function test_DepositAfterFulfillment() public {
        uint256 balanceBefore = alcx.balanceOf(alice);
        vm.prank(alice);
        vault.requestDeposit(1000e18);

        vm.warp(block.timestamp + 11);

        vm.prank(alice);
        uint256 shares = vault.deposit(1000e18, alice);

        assertEq(shares, 1000e18);
        assertEq(vault.balanceOf(alice), 1000e18);
        assertEq(alcx.balanceOf(address(vault)), 1000e18);
        assertEq(alcx.balanceOf(alice), balanceBefore - 1000e18);
    }

    function test_DepositRevertsIfNotFulfillable() public {
        vm.prank(alice);
        vault.requestDeposit(1000e18);

        // No time warp — not fulfillable
        vm.prank(alice);
        vm.expectRevert(VqALCX.RequestNotFulfillable.selector);
        vault.deposit(1000e18, alice);
    }

    function test_PartialClaimRetainsRemainder() public {
        vm.prank(alice);
        vault.requestDeposit(1000e18);

        vm.warp(block.timestamp + 11);

        vm.startPrank(alice);
        vault.deposit(400e18, alice);
        assertEq(vault.maxDeposit(alice), 600e18);
        vault.deposit(600e18, alice);
        vm.stopPrank();

        assertEq(vault.balanceOf(alice), 1000e18);
    }

    // ------------------------------------------------------------------
    // Withdraw flow
    // ------------------------------------------------------------------

    function test_RequestWithdrawAndFulfill() public {
        vm.prank(alice);
        vault.requestDeposit(1000e18);
        vm.warp(block.timestamp + 11);
        vm.prank(alice);
        vault.deposit(1000e18, alice);

        assertEq(vault.balanceOf(alice), 1000e18);

        // Request withdraw: shares are escrowed in the vault
        vm.prank(alice);
        vault.requestWithdraw(1000e18);
        assertEq(vault.balanceOf(alice), 0);
        assertEq(vault.balanceOf(address(vault)), 1000e18);

        vm.warp(block.timestamp + 11);

        uint256 balanceBefore = alcx.balanceOf(alice);
        vm.prank(alice);
        vault.withdraw(1000e18, alice, alice);

        assertEq(vault.balanceOf(alice), 0);
        assertEq(alcx.balanceOf(alice), balanceBefore + 1000e18);
    }

    function test_RequestWithdrawRequiresShareBalance() public {
        vm.prank(bob);
        vm.expectRevert();
        vault.requestWithdraw(100e18);
    }

    // ------------------------------------------------------------------
    // Cancellation
    // ------------------------------------------------------------------

    function test_CancelDepositRequest() public {
        uint256 balanceBefore = alcx.balanceOf(alice);
        vm.prank(alice);
        vault.requestDeposit(1000e18);

        vm.prank(alice);
        vault.cancelDepositRequest(0);

        VqALCX.Request memory req = vault.getDepositRequest(0);
        assertTrue(req.cancelled);
        assertEq(vault.depositQueueDepth(), 0);

        // Net effect: 1% penalty of 1000 = 10 ALCX
        assertEq(alcx.balanceOf(alice), balanceBefore - 10e18);
    }

    function test_CancelWithdrawRequest() public {
        vm.prank(alice);
        vault.requestDeposit(1000e18);
        vm.warp(block.timestamp + 11);
        vm.prank(alice);
        vault.deposit(1000e18, alice);

        vm.prank(alice);
        vault.requestWithdraw(1000e18);

        vm.prank(alice);
        vault.cancelWithdrawRequest(0);

        VqALCX.Request memory req = vault.getWithdrawRequest(0);
        assertTrue(req.cancelled);
        assertEq(vault.withdrawQueueDepth(), 0);

        // Escrow returned minus 1% penalty of 1000 = 10 vqALCX burned
        assertEq(vault.balanceOf(alice), 990e18);
        assertEq(vault.totalSupply(), 990e18);
    }

    function test_CancelRevertsIfNotOwner() public {
        vm.prank(alice);
        vault.requestDeposit(1000e18);

        vm.prank(bob);
        vm.expectRevert(VqALCX.NotRequestOwner.selector);
        vault.cancelDepositRequest(0);
    }

    function test_CancelRevertsAfterFullClaim() public {
        vm.prank(alice);
        vault.requestDeposit(1000e18);
        vm.warp(block.timestamp + 11);

        vm.startPrank(alice);
        vault.deposit(1000e18, alice);
        vm.expectRevert(VqALCX.AlreadyFulfilled.selector);
        vault.cancelDepositRequest(0);
        vm.stopPrank();

        assertEq(vault.depositQueueDepth(), 0);
    }

    function test_CancelAfterPartialFillKeepsClaimableAmount() public {
        uint256 balanceBefore = alcx.balanceOf(alice);
        vm.prank(alice);
        vault.requestDeposit(1000e18);
        vm.warp(block.timestamp + 5);
        vault.drip();

        vm.prank(alice);
        vault.cancelDepositRequest(0);

        assertEq(vault.depositQueueDepth(), 0);
        // 500 unfilled refunded minus 1% penalty of 500 = 5 ALCX;
        // the filled 500 stays escrowed and claimable as shares
        assertEq(alcx.balanceOf(alice), balanceBefore - 505e18);

        vm.prank(alice);
        vault.deposit(500e18, alice);
        assertEq(vault.balanceOf(alice), 500e18);
    }

    // ------------------------------------------------------------------
    // ERC-4626 views
    // ------------------------------------------------------------------

    function test_ConvertToSharesAndAssets() public {
        assertEq(vault.convertToShares(1000e18), 1000e18);
        assertEq(vault.convertToAssets(1000e18), 1000e18);
    }

    function test_TotalAssets() public {
        vm.prank(alice);
        vault.requestDeposit(1000e18);
        vm.warp(block.timestamp + 11);
        vm.prank(alice);
        vault.deposit(1000e18, alice);

        assertEq(vault.totalAssets(), 1000e18);
    }

    // ------------------------------------------------------------------
    // Access control
    // ------------------------------------------------------------------

    function test_OnlyGovernanceCanSetParams() public {
        vm.prank(alice);
        vm.expectRevert(VqALCX.NotGovernance.selector);
        vault.setDepositBucketParams(1, 2);
    }

    function test_TwoStepGovernanceTransfer() public {
        address newGov = address(0x3333);

        vm.prank(governance);
        vault.proposeGovernance(newGov);

        vm.prank(newGov);
        vault.acceptGovernance();

        assertEq(vault.governanceAddress(), newGov);
    }

    function test_TwoStepAuctioneerTransfer() public {
        address newAuctioneer = address(0x4444);

        vm.prank(governance);
        vault.proposeAuctioneer(newAuctioneer);
        assertEq(vault.authorizedAuctioneer(), auctioneer);

        vm.prank(newAuctioneer);
        vault.acceptAuctioneer();

        assertEq(vault.authorizedAuctioneer(), newAuctioneer);
    }

    function test_AcceptAuctioneerOnlyByPending() public {
        vm.prank(governance);
        vault.proposeAuctioneer(address(0x4444));

        vm.prank(bob);
        vm.expectRevert(VqALCX.NotAuctioneer.selector);
        vault.acceptAuctioneer();
    }

    // ------------------------------------------------------------------
    // Bucket parameter bounds
    // ------------------------------------------------------------------

    function test_SetBucketParamsRejectsZeroRate() public {
        vm.prank(governance);
        vm.expectRevert(VqALCX.InvalidBucketParams.selector);
        vault.setDepositBucketParams(0, CAPACITY);
    }

    function test_SetBucketParamsRejectsCapacityBelowPending() public {
        vm.prank(alice);
        vault.requestDeposit(1000e18);

        vm.prank(governance);
        vm.expectRevert(VqALCX.InvalidBucketParams.selector);
        vault.setDepositBucketParams(RATE, 999e18);
    }

    function test_CancellationPenaltyBounds() public {
        vm.prank(governance);
        vm.expectRevert(VqALCX.InvalidPenalty.selector);
        vault.setCancellationPenaltyBps(501);

        vm.prank(governance);
        vault.setCancellationPenaltyBps(200);

        uint256 balanceBefore = alcx.balanceOf(alice);
        vm.startPrank(alice);
        vault.requestDeposit(1000e18);
        vault.cancelDepositRequest(0);
        vm.stopPrank();

        assertEq(alcx.balanceOf(alice), balanceBefore - 20e18);
    }

    // ------------------------------------------------------------------
    // Pause
    // ------------------------------------------------------------------

    function test_PauseBlocksNewEntriesAndAllowsWithdrawals() public {
        vm.prank(alice);
        vault.requestDeposit(1000e18);
        vm.warp(block.timestamp + 11);
        vm.prank(alice);
        vault.deposit(1000e18, alice);

        vm.prank(alice);
        vault.requestWithdraw(1000e18);
        vm.warp(block.timestamp + 11);

        vm.prank(governance);
        vault.pause();

        vm.startPrank(alice);
        vm.expectRevert(VqALCX.EnforcedPause.selector);
        vault.requestDeposit(100e18);
        vm.expectRevert(VqALCX.EnforcedPause.selector);
        vault.requestWithdraw(100e18);
        vm.stopPrank();

        uint256 balanceBefore = alcx.balanceOf(alice);
        vm.prank(alice);
        vault.withdraw(1000e18, alice, alice);
        assertEq(alcx.balanceOf(alice), balanceBefore + 1000e18);

        vm.prank(governance);
        vault.unpause();

        vm.prank(alice);
        vault.requestDeposit(100e18);
    }

    // ------------------------------------------------------------------
    // Auction interface
    // ------------------------------------------------------------------

    function test_MintViaAuction() public {
        vm.warp(block.timestamp + 10); // 10s * 100/s = 1000 capacity

        vm.prank(auctioneer);
        vault.mintViaAuction(alice, 500e18);

        assertEq(vault.balanceOf(alice), 500e18);
    }

    function test_MintViaAuctionCapacityExceeded() public {
        vm.warp(block.timestamp + 10); // 1000 capacity

        vm.prank(auctioneer);
        vm.expectRevert();
        vault.mintViaAuction(alice, 1001e18);
    }

    function test_MintViaAuctionOnlyAuctioneer() public {
        vm.warp(block.timestamp + 10);

        vm.prank(alice);
        vm.expectRevert(VqALCX.NotAuctioneer.selector);
        vault.mintViaAuction(alice, 500e18);
    }

    function test_BurnViaAuctionRejectsPayoutAboveBurn() public {
        vm.warp(block.timestamp + 10);

        vm.prank(auctioneer);
        vm.expectRevert(VqALCX.PayoutExceedsBurn.selector);
        vault.burnViaAuction(alice, 100e18, 101e18);
    }

    // ------------------------------------------------------------------
    // FIFO ordering
    // ------------------------------------------------------------------

    function test_FIFOOrdering() public {
        vm.prank(alice);
        vault.requestDeposit(500e18);
        vm.prank(bob);
        vault.requestDeposit(500e18);

        // Warp enough for both: 1000 total / 100 per sec = 10 sec
        vm.warp(block.timestamp + 11);

        vault.drip();

        VqALCX.Request memory req0 = vault.getDepositRequest(0);
        VqALCX.Request memory req1 = vault.getDepositRequest(1);
        assertEq(req0.filled, 500e18);
        assertEq(req1.filled, 500e18);
    }

    // ------------------------------------------------------------------
    // Double-claim prevention
    // ------------------------------------------------------------------

    function test_DepositCannotBeDoubleClaimed() public {
        vm.prank(alice);
        vault.requestDeposit(1000e18);
        vm.warp(block.timestamp + 11);

        vm.prank(alice);
        vault.deposit(1000e18, alice);
        assertEq(vault.balanceOf(alice), 1000e18);

        vm.prank(alice);
        vm.expectRevert(VqALCX.RequestNotFulfillable.selector);
        vault.deposit(1000e18, alice);

        assertEq(vault.balanceOf(alice), 1000e18);
    }

    function test_WithdrawCannotBeDoubleClaimed() public {
        vm.prank(alice);
        vault.requestDeposit(1000e18);
        vm.warp(block.timestamp + 11);
        vm.prank(alice);
        vault.deposit(1000e18, alice);

        vm.prank(alice);
        vault.requestWithdraw(1000e18);
        vm.warp(block.timestamp + 11);

        uint256 balanceBefore = alcx.balanceOf(alice);
        vm.prank(alice);
        vault.withdraw(1000e18, alice, alice);
        assertEq(alcx.balanceOf(alice), balanceBefore + 1000e18);

        vm.prank(alice);
        vm.expectRevert(VqALCX.RequestNotFulfillable.selector);
        vault.withdraw(1000e18, alice, alice);
    }

    // ------------------------------------------------------------------
    // Mint/redeem paths
    // ------------------------------------------------------------------

    function test_MintAfterFulfillment() public {
        vm.prank(alice);
        vault.requestDeposit(500e18);
        vm.warp(block.timestamp + 11);

        vm.prank(alice);
        uint256 assets = vault.mint(500e18, alice);

        assertEq(assets, 500e18);
        assertEq(vault.balanceOf(alice), 500e18);
    }

    function test_RedeemAfterFulfillment() public {
        vm.prank(alice);
        vault.requestDeposit(1000e18);
        vm.warp(block.timestamp + 11);
        vm.prank(alice);
        vault.deposit(1000e18, alice);

        vm.prank(alice);
        vault.requestWithdraw(1000e18);
        vm.warp(block.timestamp + 11);

        uint256 before = alcx.balanceOf(alice);
        vm.prank(alice);
        vault.redeem(1000e18, alice, alice);
        assertEq(alcx.balanceOf(alice), before + 1000e18);
        assertEq(vault.balanceOf(alice), 0);
    }

    // ------------------------------------------------------------------
    // Pause: claims of already-custodied funds stay open
    // ------------------------------------------------------------------

    function test_DepositClaimWhilePaused() public {
        vm.prank(alice);
        vault.requestDeposit(1000e18);
        vm.warp(block.timestamp + 11);

        vm.prank(governance);
        vault.pause();

        vm.prank(alice);
        vault.deposit(1000e18, alice);
        assertEq(vault.balanceOf(alice), 1000e18);
    }

    function test_MintClaimWhilePaused() public {
        vm.prank(alice);
        vault.requestDeposit(1000e18);
        vm.warp(block.timestamp + 11);

        vm.prank(governance);
        vault.pause();

        vm.prank(alice);
        vault.mint(1000e18, alice);
        assertEq(vault.balanceOf(alice), 1000e18);
    }

    // ------------------------------------------------------------------
    // Views quote for the caller
    // ------------------------------------------------------------------

    function test_MaxDepositQuotedForCaller() public {
        vm.prank(alice);
        vault.requestDeposit(1000e18);
        vm.warp(block.timestamp + 5);
        vault.drip();

        assertEq(vault.maxDeposit(alice), 0);
        assertEq(vault.maxMint(alice), 0);

        vm.startPrank(alice);
        assertEq(vault.maxDeposit(alice), 500e18);
        assertEq(vault.maxMint(alice), 500e18);
        vault.deposit(500e18, alice);
        vm.stopPrank();

        vm.prank(alice);
        assertEq(vault.maxDeposit(alice), 0);
    }

    // ------------------------------------------------------------------
    // Protocol revenue harvest
    // ------------------------------------------------------------------

    function test_HarvestRevenue() public {
        vm.startPrank(alice);
        vault.requestDeposit(1000e18); // deposit id 0
        vm.stopPrank();
        vm.warp(block.timestamp + 11);
        vm.prank(alice);
        vault.deposit(1000e18, alice);

        // penalty: 1% of 500 = 5 ALCX retained
        vm.startPrank(alice);
        vault.requestDeposit(500e18); // deposit id 1
        vault.cancelDepositRequest(1);
        vm.stopPrank();

        // penalty: 1% of 400 = 4 vqALCX burned, backing stays
        vm.startPrank(alice);
        vault.requestWithdraw(400e18); // withdraw id 0
        vault.cancelWithdrawRequest(0);
        vm.stopPrank();

        // discount: burn 200, pay out 180 -> 20 ALCX retained
        vm.prank(alice);
        vault.transfer(auctioneer, 200e18);
        vm.warp(block.timestamp + 10); // bank withdraw auction capacity
        vm.prank(auctioneer);
        vault.burnViaAuction(alice, 200e18, 180e18);

        // full unwind: 1000 - 4 burned - 200 to auctioneer
        vm.prank(alice);
        vault.requestWithdraw(796e18); // withdraw id 1
        vm.warp(block.timestamp + 8); // 8s * 100/s = 800 >= 796
        vm.prank(alice);
        vault.redeem(796e18, alice, alice);

        uint256 stuck = alcx.balanceOf(address(vault));
        assertEq(vault.totalSupply(), 0, "shares outstanding");
        assertEq(stuck, 29e18, "accrued revenue stuck in vault"); // 5 + 4 + 20

        // every ALCX exit path is dead at totalSupply == 0
        vm.prank(alice);
        vm.expectRevert();
        vault.withdraw(1, alice, alice);
        vm.prank(alice);
        vm.expectRevert();
        vault.redeem(1, alice, alice);
        vm.prank(alice);
        vm.expectRevert();
        vault.cancelDepositRequest(0);
        vm.prank(alice);
        vm.expectRevert();
        vault.cancelWithdrawRequest(0);
        vm.prank(auctioneer);
        vm.expectRevert();
        vault.burnViaAuction(alice, 1, 1);

        assertEq(alcx.balanceOf(address(vault)), stuck, "revenue permanently locked");

        assertEq(vault.protocolRevenue(), 29e18, "accounting matches surplus");
        vm.prank(governance);
        vault.harvestRevenue(29e18);
        assertEq(alcx.balanceOf(address(vault)), 0, "vault drained");
        assertEq(alcx.balanceOf(governance), 29e18);
        assertEq(vault.protocolRevenue(), 0);

        vm.prank(governance);
        vm.expectRevert(VqALCX.ExceedsProtocolRevenue.selector);
        vault.harvestRevenue(1);
        vm.prank(alice);
        vm.expectRevert(VqALCX.NotGovernance.selector);
        vault.harvestRevenue(0);
    }

    function test_HarvestNeverTouchesQueuedEscrow() public {
        vm.startPrank(alice);
        vault.requestDeposit(1000e18); // id 0: queued, unfilled
        vault.requestDeposit(500e18); // id 1: cancelled -> 5 ALCX penalty
        vault.cancelDepositRequest(1);
        vm.stopPrank();

        assertEq(vault.protocolRevenue(), 5e18);

        vm.prank(governance);
        vault.harvestRevenue(5e18);

        // queued escrow still there and still claims 1:1
        assertEq(alcx.balanceOf(address(vault)), 1000e18);
        vm.warp(block.timestamp + 11);
        vm.prank(alice);
        vault.deposit(1000e18, alice);
        assertEq(vault.balanceOf(alice), 1000e18);
    }

    function test_BucketRateUpperBound() public {
        uint256 cap = vault.MAX_BUCKET_RATE();

        vm.prank(governance);
        vm.expectRevert(VqALCX.InvalidBucketParams.selector);
        vault.setWithdrawBucketParams(cap + 1, CAPACITY);

        vm.prank(governance);
        vm.expectRevert(VqALCX.InvalidBucketParams.selector);
        vault.setDepositBucketParams(type(uint256).max, CAPACITY);

        // boundary rate accepted and the vault stays live under it
        vm.prank(governance);
        vault.setWithdrawBucketParams(cap, CAPACITY);

        vm.prank(alice);
        vault.requestDeposit(1000e18);
        vm.warp(block.timestamp + 11);
        vm.prank(alice);
        vault.deposit(1000e18, alice);
        vault.drip();
        assertEq(vault.balanceOf(alice), 1000e18);
    }

    // QG-2: losses are shared pro-rata; exits at the live watermark preserve it
    function test_InsolvencyLossSharedEqually() public {
        address carol = address(0x3333);
        alcx.mint(carol, 100_000e18);
        vm.startPrank(carol);
        alcx.approve(address(vault), type(uint256).max);
        vm.stopPrank();

        vm.prank(alice);
        vault.requestDeposit(1000e18);
        vm.prank(bob);
        vault.requestDeposit(1000e18);
        vm.prank(carol);
        vault.requestDeposit(1000e18);

        vm.warp(block.timestamp + 20); // budget 2000 fills alice and bob, carol stays queued
        vm.prank(alice);
        vault.deposit(1000e18, alice);
        vm.prank(bob);
        vault.deposit(1000e18, bob);

        // catastrophic external loss: 3000 -> 1000 ALCX; claims = 2000 shares + 1000 escrow
        deal(address(alcx), address(vault), 1000e18);

        assertEq(vault.watermark(), 333333333333333333, "watermark = 1/3");
        assertEq(vault.convertToAssets(1000e18), 333333333333333333000);

        // carol's queued escrow shares the same loss: (1000 - 1% penalty) * 1/3
        uint256 carolBefore = alcx.balanceOf(carol);
        vm.prank(carol);
        vault.cancelDepositRequest(2);
        assertEq(alcx.balanceOf(carol), carolBefore + 329999999999999999670);

        // alice exits first: paid her pro-rata share (claims now 2000, assets 670)
        uint256 aliceAlcxBefore = alcx.balanceOf(alice);
        vm.prank(alice);
        vault.requestWithdraw(1000e18);
        vm.warp(block.timestamp + 20);
        vm.prank(alice);
        uint256 alicePayout = vault.redeem(1000e18, alice, alice);
        assertEq(alcx.balanceOf(alice), aliceAlcxBefore + 335e18);

        // her exit preserved the watermark for the remaining claimant
        assertApproxEqAbs(vault.watermark(), 335000000000000000, 2, "exits preserve the watermark");

        // bob's identical exit pays exactly the same
        vm.prank(bob);
        vault.requestWithdraw(1000e18);
        vm.warp(block.timestamp + 20);
        vm.prank(bob);
        uint256 bobPayout = vault.redeem(1000e18, bob, bob);
        assertEq(bobPayout, alicePayout, "no first-mover advantage");

        assertEq(vault.totalSupply(), 0);
        assertEq(vault.depositLiability(), 0);
    }

    function test_HarvestBlockedWhileUnderwater() public {
        vm.startPrank(alice);
        vault.requestDeposit(1000e18); // id 0, stays queued
        vault.requestDeposit(500e18); // id 1, cancelled -> 5e18 revenue
        vault.cancelDepositRequest(1);
        vm.stopPrank();

        deal(address(alcx), address(vault), 500e18); // claims 1000 > balance 500

        vm.prank(governance);
        vm.expectRevert(VqALCX.ExceedsProtocolRevenue.selector);
        vault.harvestRevenue(5e18);
    }

    // dust cannot pin auction budget behind the drip entry cap
    function test_DustBacklogCannotRetainBudget() public {
        // 101 dust entries pin the deposit queue against the drip entry cap
        for (uint256 i = 0; i < 101; i++) {
            vm.prank(alice);
            vault.requestDeposit(1);
        }
        vm.warp(block.timestamp + 20); // 2000e18 budget accrues

        // bob's request drips: fills 100 dust entries, stops at the cap, but banks
        // the surplus beyond the 1-wei pending amount instead of retaining it
        vm.prank(bob);
        vault.requestDeposit(1000e18);
        assertGt(vault.depositAuctionCapacity(), 1999e18, "surplus banked despite pin");

        // same block, no new budget: only what pending could absorb was retained,
        // and it went to the dust entry — bob cannot claim yet
        vm.prank(bob);
        vm.expectRevert(VqALCX.RequestNotFulfillable.selector);
        vault.deposit(1000e18, bob);

        // future budget still serves the queue
        vm.warp(block.timestamp + 11);
        vm.prank(bob);
        vault.deposit(1000e18, bob);
        assertEq(vault.balanceOf(bob), 1000e18);
    }

    // ------------------------------------------------------------------
    // Watermark regression (INV-WM-6): auction exits price at the
    // pre-burn watermark, exactly like queue exits
    // ------------------------------------------------------------------

    /// @dev burnViaAuction used to burn before scaling, paying the underwater
    ///      winner at the inflated post-burn watermark (first-mover extraction).
    function test_UnderwaterAuctionExitMatchesQueueExit() public {
        vm.prank(alice);
        vault.requestDeposit(1000e18);
        vm.prank(bob);
        vault.requestDeposit(1000e18);
        vm.warp(block.timestamp + 21);
        vm.prank(alice);
        vault.deposit(1000e18, alice);
        vm.prank(bob);
        vault.deposit(1000e18, bob);

        // catastrophic external loss: claims 2000, balance 1000 -> watermark 1/2
        deal(address(alcx), address(vault), 1000e18);
        assertEq(vault.watermark(), 5e17);

        // auction exit: alice locks her shares with the auctioneer, auction burns them
        vm.prank(alice);
        vault.transfer(auctioneer, 1000e18);
        vm.warp(block.timestamp + 10); // bank withdraw auction capacity
        uint256 aliceBefore = alcx.balanceOf(alice);
        vm.prank(auctioneer);
        vault.burnViaAuction(alice, 1000e18, 1000e18);
        assertEq(alcx.balanceOf(alice) - aliceBefore, 500e18, "auction exit pays pro-rata");
        assertEq(vault.watermark(), 5e17, "INV-WM-6: ratio preserved");

        // the identical queue exit pays the same amount (500 assets burns 1000 shares)
        vm.prank(bob);
        vault.requestWithdraw(1000e18);
        vm.warp(block.timestamp + 11);
        uint256 bobBefore = alcx.balanceOf(bob);
        vm.prank(bob);
        uint256 burned = vault.withdraw(500e18, bob, bob);
        assertEq(burned, 1000e18, "shares burned for the asset-denominated exit");
        assertEq(alcx.balanceOf(bob) - bobBefore, 500e18, "queue exit pays identical pro-rata");
    }

    /// @dev With the escrow dominating claims, the payout used to exceed the
    ///      balance and revert forever, bricking the round; the pre-burn scaling
    ///      pays 450 <= 500 and settles.
    function test_UnderwaterAuctionBurnWhenEscrowDominatesClaims() public {
        vm.prank(alice);
        vault.requestDeposit(1000e18);
        vm.warp(block.timestamp + 11);
        vm.prank(alice);
        vault.deposit(1000e18, alice);

        deal(address(alcx), address(vault), 500e18); // claims 1000, balance 500
        vm.prank(alice);
        vault.transfer(auctioneer, 1000e18); // the whole supply is escrowed
        vm.warp(block.timestamp + 10);

        uint256 aliceBefore = alcx.balanceOf(alice);
        vm.prank(auctioneer);
        vault.burnViaAuction(alice, 1000e18, 900e18);
        assertEq(alcx.balanceOf(alice) - aliceBefore, 450e18, "payout scaled to the balance, no revert");
        assertEq(alcx.balanceOf(address(vault)), 50e18, "residual stays in the vault");
    }

    /// @dev Revenue is junior: after an underwater auction burn the nominal revenue
    ///      (100) exceeds the real surplus (50), so the surplus check caps the harvest.
    function test_HarvestCappedByRealSurplusAfterUnderwaterBurn() public {
        vm.prank(alice);
        vault.requestDeposit(1000e18);
        vm.warp(block.timestamp + 11);
        vm.prank(alice);
        vault.deposit(1000e18, alice);

        deal(address(alcx), address(vault), 500e18);
        vm.prank(alice);
        vault.transfer(auctioneer, 1000e18);
        vm.warp(block.timestamp + 10);
        vm.prank(auctioneer);
        vault.burnViaAuction(alice, 1000e18, 900e18);

        // balance 50, claims 0: exactly 50 is harvestable, the rest is not real surplus
        vm.prank(governance);
        vm.expectRevert(VqALCX.ExceedsProtocolRevenue.selector);
        vault.harvestRevenue(51e18);

        vm.prank(governance);
        vault.harvestRevenue(50e18);
        assertEq(alcx.balanceOf(address(vault)), 0);
        assertEq(alcx.balanceOf(governance), 50e18);
    }

    /// @dev INV-Q-11: withdraw is asset-denominated -- it pays exactly the requested
    ///      assets, burns the shares that cover them at the loss ratio, and returns
    ///      the shares burned. A request short of those shares must revert.
    function test_WithdrawPaysRequestedAssetsAndReturnsSharesBurned() public {
        vm.prank(alice);
        vault.requestDeposit(1000e18);
        vm.warp(block.timestamp + 11);
        vm.prank(alice);
        vault.deposit(1000e18, alice);

        deal(address(alcx), address(vault), 500e18); // watermark 1/2
        vm.prank(alice);
        vault.requestWithdraw(400e18); // escrow 400 shares
        vm.warp(block.timestamp + 5);
        vault.drip(); // views do not drip; persist the fill before quoting

        assertEq(vault.maxWithdraw(alice), 200e18, "maxWithdraw quotes assets");
        assertEq(vault.maxRedeem(alice), 400e18, "maxRedeem quotes shares");
        assertEq(vault.previewWithdraw(200e18), 400e18, "shares needed for 200 assets");
        assertEq(vault.previewWithdraw(201e18), 402e18, "previewWithdraw rounds up");

        // 400 shares only cover 200 assets; a 1000-asset request cannot be filled
        vm.prank(alice);
        vm.expectRevert(VqALCX.RequestNotFulfillable.selector);
        vault.withdraw(1000e18, alice, alice);

        uint256 aliceBefore = alcx.balanceOf(alice);
        vm.prank(alice);
        uint256 returned = vault.withdraw(200e18, alice, alice);
        assertEq(returned, 400e18, "returns the shares burned");
        assertEq(alcx.balanceOf(alice) - aliceBefore, 200e18, "pays exactly the requested assets");
    }

    // ------------------------------------------------------------------
    // ERC-4626 receiver/owner separation and allowances
    // ------------------------------------------------------------------

    function test_DepositMintsToReceiverNotCaller() public {
        vm.prank(alice);
        vault.requestDeposit(1000e18);
        vm.warp(block.timestamp + 11);

        vm.prank(alice);
        vault.deposit(1000e18, bob);

        assertEq(vault.balanceOf(bob), 1000e18);
        assertEq(vault.balanceOf(alice), 0);
    }

    function test_DepositByIdIsCallerOnly() public {
        vm.prank(alice);
        vault.requestDeposit(500e18);
        vm.warp(block.timestamp + 11);

        vm.prank(bob);
        vm.expectRevert(VqALCX.NotRequestOwner.selector);
        vault.depositById(0, 500e18, bob);

        vm.prank(alice);
        vault.depositById(0, 500e18, bob);
        assertEq(vault.balanceOf(bob), 500e18);
    }

    function test_ThirdPartyWithdrawSpendsAllowanceAndPaysReceiver() public {
        vm.prank(alice);
        vault.requestDeposit(1000e18);
        vm.warp(block.timestamp + 11);
        vm.prank(alice);
        vault.deposit(1000e18, alice);
        vm.prank(alice);
        vault.requestWithdraw(1000e18);
        vm.warp(block.timestamp + 11);

        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InsufficientAllowance.selector, bob, 0, 200e18));
        vault.withdraw(200e18, bob, alice);

        vm.prank(alice);
        vault.approve(bob, 400e18);

        uint256 bobAlcxBefore = alcx.balanceOf(bob);
        vm.prank(bob);
        uint256 burned = vault.withdraw(200e18, bob, alice);

        assertEq(burned, 200e18, "burns the owner's escrowed shares");
        assertEq(alcx.balanceOf(bob) - bobAlcxBefore, 200e18, "pays the receiver");
        assertEq(vault.allowance(alice, bob), 200e18, "allowance spent");
        assertEq(vault.totalSupply(), 800e18);

        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InsufficientAllowance.selector, bob, 200e18, 300e18));
        vault.withdraw(300e18, bob, alice);
    }

    function test_ThirdPartyRedeemSpendsAllowance() public {
        vm.prank(alice);
        vault.requestDeposit(1000e18);
        vm.warp(block.timestamp + 11);
        vm.prank(alice);
        vault.deposit(1000e18, alice);
        vm.prank(alice);
        vault.requestWithdraw(1000e18);
        vm.warp(block.timestamp + 11);

        vm.prank(alice);
        vault.approve(bob, 400e18);

        uint256 bobAlcxBefore = alcx.balanceOf(bob);
        vm.prank(bob);
        uint256 assets = vault.redeem(400e18, bob, alice);

        assertEq(assets, 400e18);
        assertEq(alcx.balanceOf(bob) - bobAlcxBefore, 400e18);
        assertEq(vault.allowance(alice, bob), 0, "allowance fully spent");
        assertEq(vault.totalSupply(), 600e18);
    }

    function test_WithdrawByIdChecksOwnerAndAllowance() public {
        vm.prank(alice);
        vault.requestDeposit(1000e18);
        vm.warp(block.timestamp + 11);
        vm.prank(alice);
        vault.deposit(1000e18, alice);
        vm.prank(alice);
        vault.requestWithdraw(500e18);
        vm.warp(block.timestamp + 11);

        // owner argument must match the request owner, not the caller
        vm.prank(bob);
        vm.expectRevert(VqALCX.NotRequestOwner.selector);
        vault.withdrawById(0, 100e18, bob, bob);

        vm.prank(alice);
        vault.approve(bob, 100e18);

        uint256 bobAlcxBefore = alcx.balanceOf(bob);
        vm.prank(bob);
        uint256 burned = vault.withdrawById(0, 100e18, bob, alice);

        assertEq(burned, 100e18);
        assertEq(alcx.balanceOf(bob) - bobAlcxBefore, 100e18);
        assertEq(vault.allowance(alice, bob), 0);

        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InsufficientAllowance.selector, bob, 0, 100e18));
        vault.withdrawById(0, 100e18, bob, alice);
    }

    // ------------------------------------------------------------------
    // max* quotes the largest single request, not the aggregate
    // ------------------------------------------------------------------

    function test_MaxDepositQuotesLargestSingleRequest() public {
        vm.startPrank(alice);
        vault.requestDeposit(300e18);
        vault.requestDeposit(700e18);
        vm.stopPrank();
        vm.warp(block.timestamp + 11);
        vault.drip(); // views never drip

        vm.prank(alice);
        assertEq(vault.maxDeposit(alice), 700e18);
        vm.prank(alice);
        assertEq(vault.maxMint(alice), 700e18);

        // the aggregate 1,000 is not executable in one call
        vm.prank(alice);
        vm.expectRevert(VqALCX.RequestNotFulfillable.selector);
        vault.deposit(1000e18, alice);

        vm.prank(alice);
        vault.deposit(700e18, alice);
        vm.prank(alice);
        assertEq(vault.maxDeposit(alice), 300e18);

        vm.prank(alice);
        vault.deposit(300e18, alice);
        assertEq(vault.balanceOf(alice), 1000e18);
    }

    function test_MaxWithdrawQuotesLargestSingleRequest() public {
        vm.prank(alice);
        vault.requestDeposit(1000e18);
        vm.warp(block.timestamp + 11);
        vm.prank(alice);
        vault.deposit(1000e18, alice);

        vm.startPrank(alice);
        vault.requestWithdraw(300e18);
        vault.requestWithdraw(700e18);
        vm.stopPrank();
        vm.warp(block.timestamp + 11);
        vault.drip(); // views never drip

        vm.prank(alice);
        assertEq(vault.maxRedeem(alice), 700e18);
        vm.prank(alice);
        assertEq(vault.maxWithdraw(alice), 700e18);

        vm.prank(alice);
        vm.expectRevert(VqALCX.RequestNotFulfillable.selector);
        vault.withdraw(1000e18, alice, alice);

        vm.prank(alice);
        vault.withdraw(700e18, alice, alice);
        vm.prank(alice);
        assertEq(vault.maxRedeem(alice), 300e18);
    }

    // ------------------------------------------------------------------
    // preview* conversions (INV-Q-6, INV-WM-2)
    // ------------------------------------------------------------------

    function test_PreviewConversionsAtParAndUnderwater() public {
        assertEq(vault.previewDeposit(123e18), 123e18);
        assertEq(vault.previewMint(123e18), 123e18);
        assertEq(vault.previewRedeem(123e18), 123e18);

        vm.prank(alice);
        vault.requestDeposit(1000e18);
        vm.warp(block.timestamp + 11);
        vm.prank(alice);
        vault.deposit(1000e18, alice);

        deal(address(alcx), address(vault), 500e18); // watermark 1/2

        assertEq(vault.previewRedeem(1000e18), 500e18);
        assertLe(vault.previewRedeem(400e18), 400e18, "INV-WM-2: redemption never above par");
        assertEq(vault.previewWithdraw(200e18), 400e18);
        assertEq(vault.previewDeposit(200e18), 200e18, "entry stays 1:1 underwater");
        assertEq(vault.previewMint(200e18), 200e18);
    }

    function test_PreviewWithdrawRoundsUpSharesBurned() public {
        vm.prank(alice);
        vault.requestDeposit(1000e18);
        vm.warp(block.timestamp + 11);
        vm.prank(alice);
        vault.deposit(1000e18, alice);

        deal(address(alcx), address(vault), 333e18); // watermark 0.333
        uint256 w = vault.watermark();
        assertEq(w, 333000000000000000);
        assertEq(vault.previewWithdraw(1), 4, "ceil(1e18 / w) = 4");

        vm.prank(alice);
        vault.requestWithdraw(4);
        vm.warp(block.timestamp + 1);
        vault.drip(); // views never drip

        assertEq(vault.maxWithdraw(alice), 1);

        uint256 alcxBefore = alcx.balanceOf(alice);
        vm.prank(alice);
        uint256 burned = vault.withdraw(1, alice, alice);
        assertEq(burned, 4, "burns the rounded-up share amount");
        assertEq(alcx.balanceOf(alice) - alcxBefore, 1);
        assertGe(vault.watermark() + 2, w, "INV-WM-6: exit preserves the ratio");
    }

    function test_PreviewWithdrawAtZeroWatermark() public {
        vm.prank(alice);
        vault.requestDeposit(1000e18);
        vm.warp(block.timestamp + 11);
        vm.prank(alice);
        vault.deposit(1000e18, alice);

        deal(address(alcx), address(vault), 0);

        assertEq(vault.watermark(), 0);
        assertEq(vault.previewWithdraw(0), 0);
        assertEq(vault.previewWithdraw(1), type(uint256).max);
        assertEq(vault.previewRedeem(1000e18), 0);
        assertEq(vault.convertToAssets(1000e18), 0);
    }

    // ------------------------------------------------------------------
    // Authorization negatives
    // ------------------------------------------------------------------

    function test_AcceptGovernanceOnlyByPending() public {
        address newGov = address(0x3333);

        vm.prank(governance);
        vault.proposeGovernance(newGov);

        vm.prank(bob);
        vm.expectRevert(VqALCX.NotGovernance.selector);
        vault.acceptGovernance();
        assertEq(vault.governanceAddress(), governance, "failed accept changes nothing");

        vm.prank(newGov);
        vault.acceptGovernance();
        assertEq(vault.governanceAddress(), newGov);
    }

    function test_OnlyGovernanceCanSetWithdrawParamsAndPenalty() public {
        vm.prank(alice);
        vm.expectRevert(VqALCX.NotGovernance.selector);
        vault.setWithdrawBucketParams(RATE, CAPACITY);

        vm.prank(alice);
        vm.expectRevert(VqALCX.NotGovernance.selector);
        vault.setCancellationPenaltyBps(200);
    }

    function test_OnlyGovernanceCanProposeRoles() public {
        vm.prank(alice);
        vm.expectRevert(VqALCX.NotGovernance.selector);
        vault.proposeGovernance(alice);

        vm.prank(alice);
        vm.expectRevert(VqALCX.NotGovernance.selector);
        vault.proposeAuctioneer(alice);
    }

    function test_OnlyGovernanceCanPause() public {
        vm.prank(alice);
        vm.expectRevert(VqALCX.NotGovernance.selector);
        vault.pause();

        vm.prank(alice);
        vm.expectRevert(VqALCX.NotGovernance.selector);
        vault.unpause();
    }

    function test_BurnViaAuctionOnlyAuctioneer() public {
        vm.warp(block.timestamp + 10);

        vm.prank(alice);
        vm.expectRevert(VqALCX.NotAuctioneer.selector);
        vault.burnViaAuction(alice, 1, 1);
    }

    // ------------------------------------------------------------------
    // Auction-hook pause semantics
    // ------------------------------------------------------------------

    function test_MintViaAuctionBlockedWhilePaused() public {
        vm.warp(block.timestamp + 10);
        vm.prank(governance);
        vault.pause();

        vm.prank(auctioneer);
        vm.expectRevert(VqALCX.EnforcedPause.selector);
        vault.mintViaAuction(alice, 500e18);
    }

    function test_BurnViaAuctionAllowedWhilePaused() public {
        vm.prank(alice);
        vault.requestDeposit(1000e18);
        vm.warp(block.timestamp + 11);
        vm.prank(alice);
        vault.deposit(1000e18, alice);
        vm.warp(block.timestamp + 10); // bank withdraw auction credit

        vm.prank(alice);
        vault.transfer(auctioneer, 500e18);

        vm.prank(governance);
        vault.pause();

        uint256 aliceBefore = alcx.balanceOf(alice);
        vm.prank(auctioneer);
        vault.burnViaAuction(alice, 500e18, 500e18);

        assertEq(alcx.balanceOf(alice) - aliceBefore, 500e18, "exit stays open while paused");
        assertEq(vault.totalSupply(), 500e18);
        assertTrue(vault.paused());
    }

    // ------------------------------------------------------------------
    // INV-Q-8: pending amounts equal the open requests
    // ------------------------------------------------------------------

    function test_QueuePendingEqualsOpenRequests() public {
        vm.prank(alice);
        vault.requestDeposit(400e18);
        vm.prank(bob);
        vault.requestDeposit(600e18);

        assertEq(vault.depositQueueDepth(), 1000e18);
        assertEq(_openDepositRequests(), vault.depositQueueDepth());

        vm.warp(block.timestamp + 5); // 500 budget: alice filled, bob half filled
        vault.drip();

        assertEq(vault.depositQueueDepth(), 500e18);
        assertEq(_openDepositRequests(), vault.depositQueueDepth());

        vm.prank(bob);
        vault.cancelDepositRequest(1);

        assertEq(vault.depositQueueDepth(), 0);
        assertEq(_openDepositRequests(), 0);

        // withdraw queue follows the same accounting
        vm.prank(alice);
        vault.deposit(400e18, alice);
        vm.prank(alice);
        vault.requestWithdraw(400e18);

        assertEq(vault.withdrawQueueDepth(), 400e18);
        assertEq(_openWithdrawRequests(), vault.withdrawQueueDepth());

        vm.warp(block.timestamp + 2); // 200 budget
        vault.drip();

        assertEq(vault.withdrawQueueDepth(), 200e18);
        assertEq(_openWithdrawRequests(), vault.withdrawQueueDepth());

        vm.prank(alice);
        vault.cancelWithdrawRequest(0);

        assertEq(vault.withdrawQueueDepth(), 0);
        assertEq(_openWithdrawRequests(), 0);
    }

    function _openDepositRequests() internal view returns (uint256 sum) {
        (,,, uint256 tail,,,,) = vault.depositBucket();
        for (uint256 id = 0; id < tail; id++) {
            VqALCX.Request memory req = vault.getDepositRequest(id);
            if (!req.cancelled) sum += req.amount - req.filled;
        }
    }

    function _openWithdrawRequests() internal view returns (uint256 sum) {
        (,,, uint256 tail,,,,) = vault.withdrawBucket();
        for (uint256 id = 0; id < tail; id++) {
            VqALCX.Request memory req = vault.getWithdrawRequest(id);
            if (!req.cancelled) sum += req.amount - req.filled;
        }
    }
}
