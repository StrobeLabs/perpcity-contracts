// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { Errors } from "src/libraries/Errors.sol";
import { AdjustTakerParams } from "src/libraries/Structs.sol";

import { Base } from "../../Base.sol";

/// @dev adjustTaker checks reduceOnly before settlement or swaps.
/// This suite owns that gate's sign and magnitude branches; action effects live in AdjustTaker.t.sol.
contract ReduceOnlyTest is Base {
    function setUp() public override {
        super.setUp();
        openMaker1();
        openMaker2();
        openTaker1();
        openTaker2();
    }

    // Reverts

    function test_adjustTaker_Reverts_ReduceOnlyViolated_LongIncrease() public {
        vm.expectRevert(Errors.ReduceOnlyViolated.selector);
        vm.prank(users.taker1);
        perp.adjustTaker(adjustTakerParams(posIds.taker1, 0, 0.1e6, true));
    }

    function test_adjustTaker_Reverts_ReduceOnlyViolated_ShortIncrease() public {
        vm.expectRevert(Errors.ReduceOnlyViolated.selector);
        vm.prank(users.taker2);
        perp.adjustTaker(adjustTakerParams(posIds.taker2, 0, -0.1e6, true));
    }

    function test_adjustTaker_Reverts_ReduceOnlyViolated_SideFlip() public {
        uint256[2] memory ids = [posIds.taker1, posIds.taker2];
        address[2] memory holders = [users.taker1, users.taker2];
        for (uint256 i; i < ids.length; ++i) {
            int256 pre = perp.positions(ids[i]).delta.amount0();
            vm.expectRevert(Errors.ReduceOnlyViolated.selector);
            vm.prank(holders[i]);
            perp.adjustTaker(adjustTakerParams(ids[i], 0, -(pre * 2), true));
        }
    }

    function test_adjustTaker_Reverts_ReduceOnlyViolated_ExtremeDelta() public {
        // Build with a bounded delta first: the default fee bound cannot take the extreme values.
        AdjustTakerParams memory params = adjustTakerParams(posIds.taker1, 0, 1, true);
        params.perpDelta = type(int256).max;
        vm.expectRevert(Errors.ReduceOnlyViolated.selector);
        vm.prank(users.taker1);
        perp.adjustTaker(params);

        params = adjustTakerParams(posIds.taker2, 0, -1, true);
        params.perpDelta = type(int256).min;
        vm.expectRevert(Errors.ReduceOnlyViolated.selector);
        vm.prank(users.taker2);
        perp.adjustTaker(params);
    }

    // Happy paths

    function test_adjustTaker_ReduceOnlyLongSameSideReduce() public {
        int256 pre = perp.positions(posIds.taker1).delta.amount0();
        vm.prank(users.taker1);
        perp.adjustTaker(adjustTakerParams(posIds.taker1, 0, -pre / 2, true));
        assertEq(perp.positions(posIds.taker1).delta.amount0(), pre - pre / 2);
    }

    function test_adjustTaker_ReduceOnlyShortSameSideReduce() public {
        int256 pre = perp.positions(posIds.taker2).delta.amount0();
        vm.prank(users.taker2);
        perp.adjustTaker(adjustTakerParams(posIds.taker2, 0, -pre / 2, true));
        assertEq(perp.positions(posIds.taker2).delta.amount0(), pre - pre / 2);
    }

    function test_adjustTaker_ReduceOnlyLongExactCloseClearsOwner() public {
        int256 pre = perp.positions(posIds.taker1).delta.amount0();
        vm.prank(users.taker1);
        perp.adjustTaker(adjustTakerParams(posIds.taker1, 0, -pre, true));
        assertEq(perp.positionOwner(posIds.taker1), address(0));
    }

    function test_adjustTaker_ReduceOnlyLongMarginOnlySucceeds() public {
        int256 pre = perp.positions(posIds.taker1).delta.amount0();
        uint128 marginBefore = perp.positions(posIds.taker1).margin;
        vm.prank(users.taker1);
        perp.adjustTaker(adjustTakerParams(posIds.taker1, 1e6, 0, true));
        assertEq(perp.positions(posIds.taker1).delta.amount0(), pre);
        assertEq(perp.positions(posIds.taker1).margin, marginBefore + 1e6);
    }
}
