// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test} from "@forge-std/Test.sol";
import {StdInvariant} from "@forge-std/StdInvariant.sol";
import {VqALCX} from "../../src/VqALCX.sol";
import {VqALCXHandler} from "./handlers/VqALCXHandler.sol";
import {MockALCX} from "../mocks/Mocks.sol";

/// @title VqALCX Loss-Domain Invariants
/// @notice The watermark path is only reachable after an external loss. The solvent-only
///         suite (VqALCX.invariant.t.sol) never injects loss, so these invariants cover
///         the pro-rata domain the design explicitly supports (QG-2).
contract VqALCXLossInvariantTest is StdInvariant, Test {
    VqALCX public vault;
    MockALCX public alcx;
    VqALCXHandler public handler;

    address public governance = address(0xCAFE);

    uint256 constant RATE = 100e18;
    uint256 constant CAPACITY = 10_000e18;

    function setUp() public {
        alcx = new MockALCX();
        vault = new VqALCX(address(alcx), governance, address(0));

        vm.prank(governance);
        vault.setDepositBucketParams(RATE, CAPACITY);
        vm.prank(governance);
        vault.setWithdrawBucketParams(RATE, CAPACITY);

        handler = new VqALCXHandler(address(vault), address(alcx));

        bytes4[] memory selectors = new bytes4[](8);
        selectors[0] = handler.requestDeposit.selector;
        selectors[1] = handler.requestWithdraw.selector;
        selectors[2] = handler.deposit.selector;
        selectors[3] = handler.withdraw.selector;
        selectors[4] = handler.cancelDepositRequest.selector;
        selectors[5] = handler.cancelWithdrawRequest.selector;
        selectors[6] = handler.advanceTime.selector;
        selectors[7] = handler.loseAssets.selector;

        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
        targetContract(address(handler));
    }

    // ------------------------------------------------------------------
    // INV-T-6: the watermark is a ceiling, never above 1:1
    // ------------------------------------------------------------------
    function invariant_WatermarkNeverAbovePar() public view {
        assertLe(vault.watermark(), 1e18, "INV-T-6: watermark above par");
    }

    // ------------------------------------------------------------------
    // INV-WM-2: redemption never returns more than the shares' par value
    // ------------------------------------------------------------------
    function invariant_RedemptionNeverAbovePar() public view {
        assertLe(vault.previewRedeem(1e18), 1e18, "INV-WM-2: previewRedeem above 1:1");
        assertLe(
            vault.previewRedeem(vault.totalSupply()),
            alcx.balanceOf(address(vault)),
            "INV-WM-2: scaled supply exceeds assets"
        );
    }

    // ------------------------------------------------------------------
    // INV-WM-6: every exit is ratio-preserving (no first-mover advantage).
    // The handler records the watermark around each successful exit.
    // ------------------------------------------------------------------
    function invariant_ExitsPreserveWatermark() public view {
        assertGe(
            handler.lastExitWatermarkAfter() + 2,
            handler.lastExitWatermarkBefore(),
            "INV-WM-6: exit lowered the watermark beyond rounding"
        );
    }
}
