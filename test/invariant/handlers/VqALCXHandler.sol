// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test} from "@forge-std/Test.sol";
import {VqALCX} from "../../../src/VqALCX.sol";
import {MockALCX} from "../../mocks/Mocks.sol";

/// @notice Handler for invariant testing of VqALCX vault
/// @dev Called by the invariant test fuzzer. Each function performs random but valid actions.
contract VqALCXHandler is Test {
    VqALCX public vault;
    MockALCX public alcx;

    address[] public actors;
    address public currentActor;

    // watermark around the last successful exit, for INV-WM-6 in the loss-domain suite
    uint256 public lastExitWatermarkBefore;
    uint256 public lastExitWatermarkAfter;

    uint256 public constant RATE = 100e18;
    uint256 public constant CAPACITY = 10_000e18;
    uint256 public constant INITIAL_MINT = 1_000_000e18;

    constructor(address _vault, address _alcx) {
        vault = VqALCX(_vault);
        alcx = MockALCX(_alcx);

        for (uint256 i = 0; i < 5; i++) {
            address actor = address(uint160(0x1000 + i));
            actors.push(actor);
            vm.startPrank(actor);
            alcx.approve(address(vault), type(uint256).max);
            vm.stopPrank();
        }

        for (uint256 i = 0; i < actors.length; i++) {
            alcx.mint(actors[i], INITIAL_MINT); // direct mint: deal() uses vm.record, unsupported by hevm
        }
    }

    modifier useActor(uint256 actorSeed) {
        currentActor = actors[bound(actorSeed, 0, actors.length - 1)];
        _;
    }

    function requestDeposit(uint256 actorSeed, uint256 amount) public useActor(actorSeed) {
        amount = bound(amount, 1e18, CAPACITY);
        if (vault.depositQueueDepth() + amount > CAPACITY) return;

        vm.startPrank(currentActor);
        try vault.requestDeposit(amount) {} catch {}
        vm.stopPrank();
    }

    function requestWithdraw(uint256 actorSeed, uint256 amount) public useActor(actorSeed) {
        uint256 balance = vault.balanceOf(currentActor);
        if (balance < 1e18) return; // bound() reverts when min > max
        amount = bound(amount, 1e18, balance);
        if (vault.withdrawQueueDepth() + amount > CAPACITY) return;

        vm.startPrank(currentActor);
        try vault.requestWithdraw(amount) {} catch {}
        vm.stopPrank();
    }

    function deposit(uint256 actorSeed, uint256 amount) public useActor(actorSeed) {
        amount = bound(amount, 1e18, 1000e18);
        if (alcx.balanceOf(currentActor) < amount) return;

        vm.startPrank(currentActor);
        try vault.deposit(amount, currentActor) {} catch {}
        vm.stopPrank();
    }

    function withdraw(uint256 actorSeed, uint256 amount) public useActor(actorSeed) {
        uint256 balance = vault.balanceOf(currentActor);
        if (balance < 1e18) return; // bound() reverts when min > max
        amount = bound(amount, 1e18, balance);

        uint256 watermarkBefore = vault.watermark();
        vm.startPrank(currentActor);
        try vault.withdraw(amount, currentActor, currentActor) {
            lastExitWatermarkBefore = watermarkBefore;
            lastExitWatermarkAfter = vault.watermark();
        } catch {}
        vm.stopPrank();
    }

    function cancelDepositRequest(uint256 actorSeed, uint256 requestId) public useActor(actorSeed) {
        requestId = bound(requestId, 0, 100);
        uint256 watermarkBefore = vault.watermark();
        vm.startPrank(currentActor);
        try vault.cancelDepositRequest(requestId) {
            lastExitWatermarkBefore = watermarkBefore;
            lastExitWatermarkAfter = vault.watermark();
        } catch {}
        vm.stopPrank();
    }

    function cancelWithdrawRequest(uint256 actorSeed, uint256 requestId) public useActor(actorSeed) {
        requestId = bound(requestId, 0, 100);
        uint256 watermarkBefore = vault.watermark();
        vm.startPrank(currentActor);
        try vault.cancelWithdrawRequest(requestId) {
            lastExitWatermarkBefore = watermarkBefore;
            lastExitWatermarkAfter = vault.watermark();
        } catch {}
        vm.stopPrank();
    }

    // external loss: the state the watermark exists for, excluded from the solvent-only suite
    function loseAssets(uint256 bps) public {
        uint256 balance = alcx.balanceOf(address(vault));
        if (balance == 0) return;
        uint256 cut = (balance * bound(bps, 1, 5_000)) / 10_000;
        deal(address(alcx), address(vault), balance - cut);
    }

    function advanceTime(uint256 timeSeed) public {
        uint256 time = bound(timeSeed, 1, 1 hours);
        vm.warp(block.timestamp + time);
        try vault.drip() {} catch {}
    }

    function actorsLength() public view returns (uint256) {
        return actors.length;
    }

    function getActor(uint256 i) public view returns (address) {
        return actors[i];
    }
}
