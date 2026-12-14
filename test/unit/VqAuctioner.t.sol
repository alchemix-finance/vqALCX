// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test} from "@forge-std/Test.sol";
import {VqALCX} from "../../src/VqALCX.sol";
import {VqAuctioner} from "../../src/VqAuctioner.sol";
import {MockALCX} from "../mocks/Mocks.sol";

contract VqAuctionerTest is Test {
    VqALCX public vault;
    VqAuctioner public auctioner;
    MockALCX public alcx;

    address public governance = address(0xCAFE);
    address public treasury = address(0xDEAD);
    address public alice = address(0x1111);
    address public bob = address(0x2222);

    uint256 constant RATE = 100e18;
    uint256 constant CAPACITY = 10_000e18;
    uint256 constant ROUND_DURATION = 3600; // 1 hour

    function setUp() public {
        alcx = new MockALCX();
        vault = new VqALCX(address(alcx), governance, address(0)); // no auctioneer yet

        auctioner = new VqAuctioner(address(alcx), address(vault), treasury, ROUND_DURATION);

        // Set auctioneer on vault via two-step transfer (real acceptance path)
        vm.prank(governance);
        vault.proposeAuctioneer(address(auctioner));
        auctioner.acceptVaultAuctioneer();

        vm.prank(governance);
        vault.setDepositBucketParams(RATE, CAPACITY);
        vm.prank(governance);
        vault.setWithdrawBucketParams(RATE, CAPACITY);

        alcx.mint(alice, 1_000_000e18);
        alcx.mint(bob, 1_000_000e18);

        vm.startPrank(alice);
        alcx.approve(address(vault), type(uint256).max);
        alcx.approve(address(auctioner), type(uint256).max);
        vm.stopPrank();

        vm.startPrank(bob);
        alcx.approve(address(vault), type(uint256).max);
        alcx.approve(address(auctioner), type(uint256).max);
        vm.stopPrank();
    }

    function _deploySlowBuckets() internal returns (VqALCX vault2, VqAuctioner auctioner2, MockALCX alcx2) {
        alcx2 = new MockALCX();
        vault2 = new VqALCX(address(alcx2), governance, address(0));
        auctioner2 = new VqAuctioner(address(alcx2), address(vault2), treasury, 100);
        vm.prank(governance);
        vault2.proposeAuctioneer(address(auctioner2));
        auctioner2.acceptVaultAuctioneer();
        vm.prank(governance);
        vault2.setDepositBucketParams(10e18, 10_000e18);
        vm.prank(governance);
        vault2.setWithdrawBucketParams(10e18, 10_000e18);

        alcx2.mint(alice, 1_000_000e18);
        alcx2.mint(bob, 1_000_000e18);
        alcx2.mint(address(vault2), 10_000e18);
        vm.startPrank(alice);
        alcx2.approve(address(vault2), type(uint256).max);
        alcx2.approve(address(auctioner2), type(uint256).max);
        vault2.approve(address(auctioner2), type(uint256).max);
        vm.stopPrank();
        vm.startPrank(bob);
        alcx2.approve(address(vault2), type(uint256).max);
        alcx2.approve(address(auctioner2), type(uint256).max);
        vm.stopPrank();

        return (vault2, auctioner2, alcx2);
    }

    // ------------------------------------------------------------------
    // Construction
    // ------------------------------------------------------------------

    function test_Construction() public view {
        assertEq(address(auctioner.alcx()), address(alcx));
        assertEq(address(auctioner.vqALCX()), address(vault));
        assertEq(auctioner.daoTreasury(), treasury);
        assertEq(auctioner.roundDuration(), ROUND_DURATION);
    }

    // ------------------------------------------------------------------
    // Deposit auction
    // ------------------------------------------------------------------

    function test_DepositBid() public {
        vm.warp(block.timestamp + 100); // 100 * 100 = 10,000 capacity

        uint256 roundId = auctioner.ensureDepositRound();
        assertEq(roundId, 1);

        vm.prank(alice);
        auctioner.bidDeposit(1000e18, 1050e18); // pay 1050 for 1000 vqALCX

        VqAuctioner.Round memory round = auctioner.getDepositRound(1);
        assertEq(round.highestBidder, alice);
        assertEq(round.highestBidAmount, 1000e18);
        assertEq(round.highestBidPrice, 1050e18);
    }

    function test_DepositBidRequiresPriceAboveBase() public {
        vm.prank(alice);
        vm.expectRevert(VqAuctioner.InvalidPrice.selector);
        auctioner.bidDeposit(1000e18, 999e18);
    }

    function test_DepositBidOutbids() public {
        vm.warp(block.timestamp + 100);

        auctioner.ensureDepositRound();

        vm.prank(alice);
        auctioner.bidDeposit(1000e18, 1050e18);

        uint256 aliceBalBefore = alcx.balanceOf(alice);

        vm.prank(bob);
        auctioner.bidDeposit(1000e18, 1100e18);

        assertEq(alcx.balanceOf(alice), aliceBalBefore + 1050e18);

        VqAuctioner.Round memory round = auctioner.getDepositRound(1);
        assertEq(round.highestBidder, bob);
        assertEq(round.highestBidPrice, 1100e18);
    }

    function test_DepositBidTooLow() public {
        vm.warp(block.timestamp + 100);
        auctioner.ensureDepositRound();

        vm.prank(alice);
        auctioner.bidDeposit(1000e18, 1050e18);

        vm.prank(bob);
        vm.expectRevert(VqAuctioner.BidTooLow.selector);
        auctioner.bidDeposit(1000e18, 1050e18); // same price, not higher
    }

    function test_DepositAuctionSettlement() public {
        vm.warp(block.timestamp + 100);
        auctioner.ensureDepositRound();

        vm.prank(alice);
        auctioner.bidDeposit(1000e18, 1050e18);

        vm.warp(block.timestamp + ROUND_DURATION + 1);

        uint256 treasuryBefore = alcx.balanceOf(treasury);
        auctioner.settleDepositRound(1);

        assertEq(vault.balanceOf(alice), 1000e18);
        assertEq(alcx.balanceOf(treasury), treasuryBefore + 50e18);
        assertEq(alcx.balanceOf(address(vault)), 1000e18);
    }

    function test_DepositRoundStartsNextAfterSettlement() public {
        vm.warp(block.timestamp + 100);
        auctioner.ensureDepositRound();

        vm.warp(block.timestamp + ROUND_DURATION + 1);
        auctioner.settleDepositRound(1);

        assertEq(auctioner.currentDepositRound(), 2);
    }

    // ------------------------------------------------------------------
    // Withdraw auction
    // ------------------------------------------------------------------

    function test_WithdrawBid() public {
        vm.warp(block.timestamp + 100);
        auctioner.ensureDepositRound();

        vm.prank(alice);
        auctioner.bidDeposit(1000e18, 1050e18);

        vm.warp(block.timestamp + ROUND_DURATION + 1);
        auctioner.settleDepositRound(1);

        // Alice now has 1000 vqALCX
        assertEq(vault.balanceOf(alice), 1000e18);

        vm.startPrank(alice);
        vault.approve(address(auctioner), type(uint256).max);

        // Bid in withdraw auction: burn 1000 vqALCX, want at least 970 ALCX
        auctioner.ensureWithdrawRound();
        auctioner.bidWithdraw(1000e18, 970e18);
        vm.stopPrank();

        VqAuctioner.Round memory round = auctioner.getWithdrawRound(1);
        assertEq(round.highestBidder, alice);
        assertEq(round.highestBidAmount, 1000e18);
        assertEq(round.highestBidPrice, 970e18);
    }

    function test_WithdrawBidRequiresPayoutAtOrBelowBase() public {
        vm.prank(alice);
        vm.expectRevert(VqAuctioner.InvalidPrice.selector);
        auctioner.bidWithdraw(1000e18, 1001e18);
    }

    function test_WithdrawAuctionSettlement() public {
        vm.warp(block.timestamp + 100);
        auctioner.ensureDepositRound();
        vm.prank(alice);
        auctioner.bidDeposit(1000e18, 1050e18);
        vm.warp(block.timestamp + ROUND_DURATION + 1);
        auctioner.settleDepositRound(1);

        assertEq(vault.balanceOf(alice), 1000e18);

        vm.warp(block.timestamp + 100);
        vm.startPrank(alice);
        vault.approve(address(auctioner), type(uint256).max);
        auctioner.ensureWithdrawRound();
        auctioner.bidWithdraw(1000e18, 970e18);
        vm.stopPrank();

        vm.warp(block.timestamp + ROUND_DURATION + 1);

        uint256 aliceAlcxBefore = alcx.balanceOf(alice);
        auctioner.settleWithdrawRound(1);

        assertEq(alcx.balanceOf(alice), aliceAlcxBefore + 970e18);
        assertEq(vault.balanceOf(alice), 0);
        // 30 ALCX stays in vault (discount = protocol profit)
        assertGe(alcx.balanceOf(address(vault)), 30e18);
    }

    // INV-A-4: a loss-scaled payout must never fall below the bidder's minPrice;
    // the round settles empty and the full escrow goes back instead.
    function test_WithdrawSettlementRefundsWhenWatermarkBreaksMinPrice() public {
        vm.warp(block.timestamp + 100);
        auctioner.ensureDepositRound();
        vm.prank(alice);
        auctioner.bidDeposit(1000e18, 1050e18);
        vm.warp(block.timestamp + ROUND_DURATION + 1);
        auctioner.settleDepositRound(1);
        assertEq(vault.balanceOf(alice), 1000e18);

        vm.startPrank(alice);
        vault.approve(address(auctioner), type(uint256).max);
        auctioner.ensureWithdrawRound();
        auctioner.bidWithdraw(1000e18, 970e18);
        vm.stopPrank();

        // external loss: balance 500 vs 1000 shares -> payout would be 485 < 970 floor
        deal(address(alcx), address(vault), 500e18);

        vm.warp(block.timestamp + ROUND_DURATION + 1);
        uint256 aliceAlcxBefore = alcx.balanceOf(alice);
        auctioner.settleWithdrawRound(1);

        assertEq(alcx.balanceOf(alice), aliceAlcxBefore, "no payout");
        assertEq(vault.balanceOf(alice), 1000e18, "shares returned");
        assertEq(vault.balanceOf(address(auctioner)), 0, "escrow returned");
        assertEq(vault.watermark(), 5e17, "loss untouched");

        VqAuctioner.Round memory round = auctioner.getWithdrawRound(1);
        assertTrue(round.settled);
        assertEq(round.totalFilled, 0);
        assertEq(auctioner.currentWithdrawRound(), 2);
    }

    // ------------------------------------------------------------------
    // Partial settlement when auction capacity is short
    // ------------------------------------------------------------------

    // A bid may not exceed the capacity banked at bid time: that credit only grows until
    // settlement, so the winner always fills in full and pays the premium they bid.
    function test_DepositBidCappedAtBankedCapacitySettlesInFull() public {
        (VqALCX vault2, VqAuctioner auctioner2, MockALCX alcx2) = _deploySlowBuckets();

        vm.prank(bob);
        vault2.requestDeposit(900e18);

        // 101s at 10/s = 1,010 budget; the queue absorbs 900, so 110 has banked
        vm.warp(block.timestamp + 101);

        vm.prank(alice);
        vm.expectRevert(VqAuctioner.InsufficientCapacity.selector);
        auctioner2.bidDeposit(111e18, 122e18); // 1 above the banked surplus

        uint256 aliceBefore = alcx2.balanceOf(alice);
        uint256 treasuryBefore = alcx2.balanceOf(treasury);

        vm.prank(alice);
        auctioner2.bidDeposit(110e18, 121e18); // 11 premium, fully fillable

        vm.warp(block.timestamp + 100); // round expiry (the bid started the round)
        auctioner2.settleDepositRound(1);

        assertEq(vault2.balanceOf(alice), 110e18, "fills exactly the bid");
        assertEq(alcx2.balanceOf(treasury), treasuryBefore + 11e18, "full premium collected");
        assertEq(alcx2.balanceOf(alice), aliceBefore - 121e18, "full bid charged, no proration");
        assertEq(alcx2.balanceOf(address(auctioner2)), 0);

        VqAuctioner.Round memory round = auctioner2.getDepositRound(1);
        assertTrue(round.settled);
        assertEq(round.totalFilled, 110e18);
        assertEq(auctioner2.currentDepositRound(), 2);
    }

    // A shortfall is reachable only after a mid-round rate cut (the banked credit is
    // rebased down): the winner's full escrow comes back and the round settles empty.
    function test_DepositSettlementRefundsWinnerWhenRateCutMidRound() public {
        (VqALCX vault2, VqAuctioner auctioner2, MockALCX alcx2) = _deploySlowBuckets();

        vm.warp(block.timestamp + 101); // 1,010 banked, empty queue

        vm.prank(alice);
        auctioner2.bidDeposit(1000e18, 1100e18);

        // 10x rate cut rebases the banked credit to 101
        vm.prank(governance);
        vault2.setDepositBucketParams(1e18, 10_000e18);

        vm.warp(block.timestamp + 101);

        uint256 aliceBefore = alcx2.balanceOf(alice);
        auctioner2.settleDepositRound(1);

        assertEq(vault2.balanceOf(alice), 0, "no shares minted");
        assertEq(alcx2.balanceOf(alice), aliceBefore + 1100e18, "full escrow refunded");
        assertEq(alcx2.balanceOf(address(auctioner2)), 0);

        VqAuctioner.Round memory round = auctioner2.getDepositRound(1);
        assertTrue(round.settled);
        assertEq(round.totalFilled, 0);
        assertEq(auctioner2.currentDepositRound(), 2);
    }

    function test_WithdrawBidCappedAtBankedCapacitySettlesInFull() public {
        (VqALCX vault2, VqAuctioner auctioner2, MockALCX alcx2) = _deploySlowBuckets();

        deal(address(vault2), bob, 100e18, true);
        deal(address(vault2), alice, 1000e18, true);

        vm.prank(bob);
        vault2.requestWithdraw(100e18);

        // 101s at 10/s = 1,010 budget; the queue absorbs 100, so 910 has banked
        vm.warp(block.timestamp + 101);

        vm.prank(alice);
        vm.expectRevert(VqAuctioner.InsufficientCapacity.selector);
        auctioner2.bidWithdraw(911e18, 902e18); // 1 above the banked surplus

        vm.prank(alice);
        auctioner2.bidWithdraw(910e18, 901e18); // 9 discount, fully fillable

        vm.warp(block.timestamp + 100); // round expiry (the bid started the round)
        uint256 aliceAlcxBefore = alcx2.balanceOf(alice);
        auctioner2.settleWithdrawRound(1);

        assertEq(alcx2.balanceOf(alice), aliceAlcxBefore + 901e18, "full floor paid");
        assertEq(vault2.balanceOf(alice), 90e18, "exactly the bid amount burned");
        assertEq(vault2.balanceOf(address(auctioner2)), 0);

        VqAuctioner.Round memory round = auctioner2.getWithdrawRound(1);
        assertTrue(round.settled);
        assertEq(round.totalFilled, 910e18);
        assertEq(auctioner2.currentWithdrawRound(), 2);
    }

    function test_WithdrawSettlementRefundsWinnerWhenRateCutMidRound() public {
        (VqALCX vault2, VqAuctioner auctioner2, MockALCX alcx2) = _deploySlowBuckets();

        deal(address(vault2), alice, 1000e18, true);

        vm.warp(block.timestamp + 101); // 1,010 banked, empty queue

        vm.prank(alice);
        auctioner2.bidWithdraw(1000e18, 1000e18);

        // 10x rate cut rebases the banked credit to 101
        vm.prank(governance);
        vault2.setWithdrawBucketParams(1e18, 10_000e18);

        vm.warp(block.timestamp + 101);

        uint256 aliceAlcxBefore = alcx2.balanceOf(alice);
        auctioner2.settleWithdrawRound(1);

        assertEq(vault2.balanceOf(alice), 1000e18, "all shares returned");
        assertEq(alcx2.balanceOf(alice), aliceAlcxBefore, "no payout");
        assertEq(vault2.balanceOf(address(auctioner2)), 0);

        VqAuctioner.Round memory round = auctioner2.getWithdrawRound(1);
        assertTrue(round.settled);
        assertEq(round.totalFilled, 0);
        assertEq(auctioner2.currentWithdrawRound(), 2);
    }

    // Regression (auction revenue leak): a huge bid at a near-1:1 per-share price used to
    // outrank a small higher-rate bid on total premium and then settle prorated, keeping the
    // round's premium near zero. Sizing to sellable capacity makes it revert instead.
    function test_HugeDepositBidCannotOutrankBankedCapacity() public {
        vm.warp(block.timestamp + 10); // 10s * 100/s = 1,000 banked

        uint256 aliceStart = alcx.balanceOf(alice);
        vm.prank(alice);
        auctioner.bidDeposit(1000e18, 1050e18); // 50 premium

        // 51 total premium beats Alice on the ranking metric, but only 1,000 shares of the
        // 360,000 nominal round capacity are actually sellable.
        vm.prank(bob);
        vm.expectRevert(VqAuctioner.InsufficientCapacity.selector);
        auctioner.bidDeposit(360_000e18, 360_051e18);

        uint256 treasuryBefore = alcx.balanceOf(treasury);

        vm.warp(block.timestamp + ROUND_DURATION);
        auctioner.settleDepositRound(1);

        assertEq(vault.balanceOf(alice), 1000e18, "honest bid fills in full");
        assertEq(alcx.balanceOf(alice), aliceStart - 1050e18, "no proration, full price charged");
        assertEq(alcx.balanceOf(treasury), treasuryBefore + 50e18, "full premium reaches the DAO");
        assertEq(auctioner.getDepositRound(1).totalFilled, 1000e18);
    }

    function test_HugeWithdrawBidCannotOutrankBankedCapacity() public {
        deal(address(vault), alice, 1000e18, true);
        alcx.mint(address(vault), 10_000e18); // back the withdrawal payout

        vm.prank(alice);
        vault.approve(address(auctioner), type(uint256).max);

        vm.warp(block.timestamp + 10); // 10s * 100/s = 1,000 banked

        vm.prank(alice);
        auctioner.bidWithdraw(1000e18, 950e18); // 50 discount

        vm.prank(bob);
        vm.expectRevert(VqAuctioner.InsufficientCapacity.selector);
        auctioner.bidWithdraw(360_000e18, 359_949e18); // 51 discount, unburnable size

        uint256 aliceBefore = alcx.balanceOf(alice);
        uint256 vaultBefore = alcx.balanceOf(address(vault));

        vm.warp(block.timestamp + ROUND_DURATION);
        auctioner.settleWithdrawRound(1);

        assertEq(vault.balanceOf(alice), 0, "exactly the bid amount burned");
        assertEq(alcx.balanceOf(alice), aliceBefore + 950e18, "full floor paid");
        assertEq(alcx.balanceOf(address(vault)), vaultBefore - 950e18, "discount stays in the vault");
        assertEq(auctioner.getWithdrawRound(1).totalFilled, 1000e18);
    }

    // ------------------------------------------------------------------
    // Round expiry
    // ------------------------------------------------------------------

    function test_BidAfterRoundExpiry() public {
        vm.warp(block.timestamp + 100);
        auctioner.ensureDepositRound();

        vm.warp(block.timestamp + ROUND_DURATION + 1);

        vm.prank(alice);
        vm.expectRevert(VqAuctioner.RoundNotActive.selector);
        auctioner.bidDeposit(1000e18, 1050e18);
    }

    function test_NoBidsSettlement() public {
        vm.warp(block.timestamp + 100);
        auctioner.ensureDepositRound();

        vm.warp(block.timestamp + ROUND_DURATION + 1);
        auctioner.settleDepositRound(1); // no bids

        assertEq(auctioner.currentDepositRound(), 2);
    }

    // ------------------------------------------------------------------
    // Auction capacity bounded by bucket rate
    // ------------------------------------------------------------------

    function test_AuctionCapacityBoundedByRate() public {
        vm.warp(block.timestamp + 100); // 100s * 100/s = 10,000 capacity

        auctioner.ensureDepositRound();

        VqAuctioner.Round memory round = auctioner.getDepositRound(1);
        assertEq(round.capacity, RATE * ROUND_DURATION);
    }

    // ------------------------------------------------------------------
    // INV-A-3: Auctioneer ALCX balance = 0 after settlement
    // ------------------------------------------------------------------

    function test_AuctioneerAlcxBalanceZeroAfterDepositSettlement() public {
        vm.warp(block.timestamp + 100);
        auctioner.ensureDepositRound();

        vm.prank(alice);
        auctioner.bidDeposit(1000e18, 1050e18);

        vm.warp(block.timestamp + ROUND_DURATION + 1);
        auctioner.settleDepositRound(1);

        assertEq(alcx.balanceOf(address(auctioner)), 0, "INV-A-3: ALCX left in auctioneer");
    }

    function test_AuctioneerVqALCXBalanceZeroAfterWithdrawSettlement() public {
        vm.warp(block.timestamp + 100);
        auctioner.ensureDepositRound();
        vm.prank(alice);
        auctioner.bidDeposit(1000e18, 1050e18);
        vm.warp(block.timestamp + ROUND_DURATION + 1);
        auctioner.settleDepositRound(1);

        vm.warp(block.timestamp + 100);
        vm.startPrank(alice);
        vault.approve(address(auctioner), type(uint256).max);
        auctioner.ensureWithdrawRound();
        auctioner.bidWithdraw(1000e18, 970e18);
        vm.stopPrank();

        vm.warp(block.timestamp + ROUND_DURATION + 1);
        auctioner.settleWithdrawRound(1);

        assertEq(vault.balanceOf(address(auctioner)), 0, "INV-A-3: vqALCX left in auctioneer");
    }

    // ------------------------------------------------------------------
    // Settlement restricted to the live round
    // ------------------------------------------------------------------

    function test_SettleDepositRoundRejectsNonCurrentRoundId() public {
        vm.warp(block.timestamp + 100);
        auctioner.ensureDepositRound();

        vm.prank(alice);
        auctioner.bidDeposit(1000e18, 1050e18);

        vm.expectRevert(VqAuctioner.RoundNotActive.selector);
        auctioner.settleDepositRound(0);

        vm.expectRevert(VqAuctioner.RoundNotActive.selector);
        auctioner.settleDepositRound(2);

        assertEq(auctioner.currentDepositRound(), 1);

        VqAuctioner.Round memory round = auctioner.getDepositRound(1);
        assertFalse(round.settled);
        assertEq(round.highestBidder, alice);
    }

    function test_SettleWithdrawRoundRejectsNonCurrentRoundId() public {
        vm.warp(block.timestamp + 100);
        auctioner.ensureWithdrawRound();

        vm.expectRevert(VqAuctioner.RoundNotActive.selector);
        auctioner.settleWithdrawRound(0);

        vm.expectRevert(VqAuctioner.RoundNotActive.selector);
        auctioner.settleWithdrawRound(2);

        assertEq(auctioner.currentWithdrawRound(), 1);

        VqAuctioner.Round memory round = auctioner.getWithdrawRound(1);
        assertFalse(round.settled);
    }

    // ------------------------------------------------------------------
    // Revenue-ranked bidding
    // ------------------------------------------------------------------

    function test_WithdrawBidRejectsDustFloorBid() public {
        vm.warp(block.timestamp + 100);
        auctioner.ensureDepositRound();

        vm.prank(bob);
        vault.requestDeposit(1000e18);
        vm.prank(alice);
        auctioner.bidDeposit(1000e18, 1050e18);

        vm.warp(block.timestamp + 11); // fill bob's queue request
        vm.prank(bob);
        vault.deposit(1000e18, bob);

        vm.warp(block.timestamp + ROUND_DURATION);
        auctioner.settleDepositRound(1);
        assertEq(vault.balanceOf(alice), 1000e18);
        assertEq(vault.balanceOf(bob), 1000e18);

        vm.startPrank(alice);
        vault.approve(address(auctioner), type(uint256).max);
        vm.stopPrank();
        vm.startPrank(bob);
        vault.approve(address(auctioner), type(uint256).max);
        vm.stopPrank();

        auctioner.ensureWithdrawRound();

        vm.prank(alice);
        auctioner.bidWithdraw(1000e18, 970e18); // honest exit: 30e18 discount to the protocol

        // post-fix: dust floor bid reverts (discount 1 wei < 30e18)
        vm.prank(bob);
        vm.expectRevert(VqAuctioner.BidTooLow.selector);
        auctioner.bidWithdraw(1, 0);

        uint256 aliceAlcxBefore = alcx.balanceOf(alice);
        vm.warp(block.timestamp + ROUND_DURATION + 1);
        auctioner.settleWithdrawRound(1);

        VqAuctioner.Round memory round = auctioner.getWithdrawRound(1);
        assertEq(round.highestBidder, alice, "honest bidder keeps the round");
        assertEq(round.totalFilled, 1000e18);
        assertEq(alcx.balanceOf(alice), aliceAlcxBefore + 970e18, "exit executed");
        assertEq(vault.balanceOf(alice), 0);
        assertGe(alcx.balanceOf(address(vault)) - vault.totalSupply(), 30e18, "discount kept as revenue");
    }

    function test_DepositBidRejectsZeroPremiumOutbid() public {
        vm.warp(block.timestamp + 100);
        auctioner.ensureDepositRound();

        vm.prank(alice);
        auctioner.bidDeposit(100e18, 150e18); // premium 50e18

        // post-fix: zero-premium 1:1 bid reverts (premium 0 < 50e18)
        vm.prank(bob);
        vm.expectRevert(VqAuctioner.BidTooLow.selector);
        auctioner.bidDeposit(3600e18, 3600e18);

        vm.warp(block.timestamp + ROUND_DURATION + 1);
        uint256 treasuryBefore = alcx.balanceOf(treasury);
        auctioner.settleDepositRound(1);

        assertEq(alcx.balanceOf(treasury), treasuryBefore + 50e18, "premium collected");
        assertEq(vault.balanceOf(alice), 100e18);
    }

    function test_WithdrawBidRankingByDiscount() public {
        vm.warp(block.timestamp + 100);
        auctioner.ensureDepositRound();

        vm.prank(bob);
        vault.requestDeposit(1000e18);
        vm.prank(alice);
        auctioner.bidDeposit(1000e18, 1050e18);

        vm.warp(block.timestamp + 11); // fill bob's queue request
        vm.prank(bob);
        vault.deposit(1000e18, bob);

        vm.warp(block.timestamp + ROUND_DURATION);
        auctioner.settleDepositRound(1);

        vm.startPrank(alice);
        vault.approve(address(auctioner), type(uint256).max);
        vm.stopPrank();
        vm.startPrank(bob);
        vault.approve(address(auctioner), type(uint256).max);
        vm.stopPrank();

        auctioner.ensureWithdrawRound();

        vm.prank(alice);
        auctioner.bidWithdraw(1000e18, 970e18); // discount 30e18

        uint256 aliceVqBefore = vault.balanceOf(alice);
        vm.prank(bob);
        auctioner.bidWithdraw(1000e18, 900e18); // discount 100e18 replaces

        assertEq(vault.balanceOf(alice), aliceVqBefore + 1000e18, "outbid bidder refunded");

        VqAuctioner.Round memory round = auctioner.getWithdrawRound(1);
        assertEq(round.highestBidder, bob);
        assertEq(round.highestBidPrice, 900e18);

        // equal discount keeps the incumbent
        // equal discount keeps the incumbent
        vm.prank(alice);
        vm.expectRevert(VqAuctioner.BidTooLow.selector);
        auctioner.bidWithdraw(500e18, 400e18); // discount 100e18
    }

    // ------------------------------------------------------------------
    // Auctioneer rotation with an expired unsettled round
    // ------------------------------------------------------------------

    // rotation never strands the winner's principal: rounds settle empty, escrow refunded
    function test_RotationRefundsUnsettledDepositBid() public {
        vm.warp(block.timestamp + 100);
        auctioner.ensureDepositRound();

        uint256 aliceBefore = alcx.balanceOf(alice);
        vm.prank(alice);
        auctioner.bidDeposit(1000e18, 1050e18);

        vm.warp(block.timestamp + ROUND_DURATION + 1); // round expires, no more outbids

        VqAuctioner replacement = new VqAuctioner(address(alcx), address(vault), treasury, ROUND_DURATION);
        vm.prank(governance);
        vault.proposeAuctioneer(address(replacement));
        replacement.acceptVaultAuctioneer();

        // permissionless settlement from the retired auctioneer makes the winner whole
        auctioner.settleDepositRound(1);

        assertEq(alcx.balanceOf(alice), aliceBefore, "full escrow refunded");
        assertEq(alcx.balanceOf(address(auctioner)), 0);

        VqAuctioner.Round memory round = auctioner.getDepositRound(1);
        assertTrue(round.settled);
        assertEq(round.totalFilled, 0);
        assertEq(auctioner.currentDepositRound(), 2, "rounds rotate");
    }

    function test_RotationRefundsUnsettledWithdrawBid() public {
        vm.warp(block.timestamp + 100);
        auctioner.ensureDepositRound();
        vm.prank(alice);
        auctioner.bidDeposit(1000e18, 1050e18);
        vm.warp(block.timestamp + ROUND_DURATION + 1);
        auctioner.settleDepositRound(1);
        assertEq(vault.balanceOf(alice), 1000e18);

        vm.startPrank(alice);
        vault.approve(address(auctioner), type(uint256).max);
        auctioner.ensureWithdrawRound();
        auctioner.bidWithdraw(1000e18, 970e18);
        vm.stopPrank();

        vm.warp(block.timestamp + ROUND_DURATION + 1);

        VqAuctioner replacement = new VqAuctioner(address(alcx), address(vault), treasury, ROUND_DURATION);
        vm.prank(governance);
        vault.proposeAuctioneer(address(replacement));
        replacement.acceptVaultAuctioneer();

        auctioner.settleWithdrawRound(1);

        assertEq(vault.balanceOf(alice), 1000e18, "full escrow refunded");
        assertEq(vault.balanceOf(address(auctioner)), 0);

        VqAuctioner.Round memory round = auctioner.getWithdrawRound(1);
        assertTrue(round.settled);
        assertEq(round.totalFilled, 0);
        assertEq(auctioner.currentWithdrawRound(), 2, "rounds rotate");
    }

    // ------------------------------------------------------------------
    // Round timing and paused-vault settlement
    // ------------------------------------------------------------------

    function test_SettleDepositBeforeEndReverts() public {
        vm.warp(block.timestamp + 100);
        auctioner.ensureDepositRound();
        vm.prank(alice);
        auctioner.bidDeposit(1000e18, 1050e18);

        vm.warp(block.timestamp + 10); // still inside the 1h round
        vm.expectRevert(VqAuctioner.RoundNotActive.selector);
        auctioner.settleDepositRound(1);

        assertFalse(auctioner.getDepositRound(1).settled);
        assertEq(auctioner.currentDepositRound(), 1);
    }

    function test_SettleWithdrawBeforeEndReverts() public {
        vm.warp(block.timestamp + 100);
        auctioner.ensureWithdrawRound();

        vm.warp(block.timestamp + 10);
        vm.expectRevert(VqAuctioner.RoundNotActive.selector);
        auctioner.settleWithdrawRound(1);

        assertFalse(auctioner.getWithdrawRound(1).settled);
        assertEq(auctioner.currentWithdrawRound(), 1);
    }

    // A paused vault must not strand the deposit winner's principal.
    function test_PausedVaultRefundsDepositWinner() public {
        vm.warp(block.timestamp + 100);
        auctioner.ensureDepositRound();
        uint256 aliceBefore = alcx.balanceOf(alice);
        vm.prank(alice);
        auctioner.bidDeposit(1000e18, 1050e18);

        vm.warp(block.timestamp + ROUND_DURATION + 1);
        vm.prank(governance);
        vault.pause();

        auctioner.settleDepositRound(1); // permissionless

        assertEq(alcx.balanceOf(alice), aliceBefore, "full escrow refunded");
        assertEq(vault.balanceOf(alice), 0, "no shares minted");
        assertEq(alcx.balanceOf(address(auctioner)), 0);

        VqAuctioner.Round memory round = auctioner.getDepositRound(1);
        assertTrue(round.settled);
        assertEq(round.totalFilled, 0);
        assertEq(auctioner.currentDepositRound(), 2);
    }

    function test_NoBidWithdrawRoundSettlesEmpty() public {
        vm.warp(block.timestamp + 100);
        auctioner.ensureWithdrawRound();

        vm.warp(block.timestamp + ROUND_DURATION + 1);
        auctioner.settleWithdrawRound(1);

        VqAuctioner.Round memory round = auctioner.getWithdrawRound(1);
        assertTrue(round.settled);
        assertEq(round.totalFilled, 0);
        assertEq(auctioner.currentWithdrawRound(), 2);
    }

    function test_ConstructorRejectsInvalidParams() public {
        vm.expectRevert(VqAuctioner.InvalidConstructorParams.selector);
        new VqAuctioner(address(0), address(vault), treasury, ROUND_DURATION);

        vm.expectRevert(VqAuctioner.InvalidConstructorParams.selector);
        new VqAuctioner(address(alcx), address(0), treasury, ROUND_DURATION);

        vm.expectRevert(VqAuctioner.InvalidConstructorParams.selector);
        new VqAuctioner(address(alcx), address(vault), address(0), ROUND_DURATION);

        vm.expectRevert(VqAuctioner.InvalidConstructorParams.selector);
        new VqAuctioner(address(alcx), address(vault), treasury, 0);
    }
}
