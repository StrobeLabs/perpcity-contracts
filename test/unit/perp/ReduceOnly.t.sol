// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../Base.sol";

import "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import "src/libraries/Structs.sol";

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

    function test_reduceOnly_Reverts_LongIncrease() public {
        vm.expectRevert(Errors.ReduceOnlyViolated.selector);
        vm.prank(users.taker1);
        perp.adjustTaker(adjustTakerParams(posIds.taker1, 0, 0.1e6, true));
    }

    function test_reduceOnly_Reverts_ShortIncrease() public {
        vm.expectRevert(Errors.ReduceOnlyViolated.selector);
        vm.prank(users.taker2);
        perp.adjustTaker(adjustTakerParams(posIds.taker2, 0, -0.1e6, true));
    }

    function test_reduceOnly_Reverts_LongToShort() public {
        int256 pre = position(perp, posIds.taker1).delta.amount0();
        vm.expectRevert(Errors.ReduceOnlyViolated.selector);
        vm.prank(users.taker1);
        perp.adjustTaker(adjustTakerParams(posIds.taker1, 0, -(pre * 2), true));
    }

    // Happy paths

    function test_reduceOnly_LongSameSideReduce() public {
        int256 pre = position(perp, posIds.taker1).delta.amount0();
        vm.prank(users.taker1);
        perp.adjustTaker(adjustTakerParams(posIds.taker1, 0, -pre / 2, true));
        assertEq(position(perp, posIds.taker1).delta.amount0(), pre - pre / 2);
    }

    function test_reduceOnly_ShortSameSideReduce() public {
        int256 pre = position(perp, posIds.taker2).delta.amount0();
        vm.prank(users.taker2);
        perp.adjustTaker(adjustTakerParams(posIds.taker2, 0, -pre / 2, true));
        assertEq(position(perp, posIds.taker2).delta.amount0(), pre - pre / 2);
    }

    function test_reduceOnly_LongExactCloseClearsOwner() public {
        int256 pre = position(perp, posIds.taker1).delta.amount0();
        vm.prank(users.taker1);
        perp.adjustTaker(adjustTakerParams(posIds.taker1, 0, -pre, true));
    }

    function test_reduceOnly_LongMarginOnlySucceeds() public {
        int256 pre = position(perp, posIds.taker1).delta.amount0();
        uint128 marginBefore = position(perp, posIds.taker1).margin;
        vm.prank(users.taker1);
        perp.adjustTaker(adjustTakerParams(posIds.taker1, 1e6, 0, true));
        assertEq(position(perp, posIds.taker1).delta.amount0(), pre);
        assertEq(position(perp, posIds.taker1).margin, marginBefore + 1e6);
    }
}
