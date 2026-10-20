// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../Base.sol";
import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import "src/libraries/Structs.sol";
import {FlatMarginRatios} from "../../utils/PerpTestModules.sol";

contract ReduceOnlyTest is Base {
    using SafeTransferLib for address;

    function setUp() public override {
        super.setUp();
        openMaker1();
        openMaker2();
        openTaker1();
        openTaker2();
    }

    function _adjust(uint256 posId, int128 marginDelta, int256 perpDelta, bool reduceOnly, uint256 amt1Limit)
        internal
        pure
        returns (AdjustTakerParams memory)
    {
        return AdjustTakerParams({
            posId: posId,
            marginDelta: marginDelta,
            perpDelta: perpDelta,
            amt1Limit: amt1Limit,
            maxTotalFee: boundUSwapFee(perpDelta),
            reduceOnly: reduceOnly,
            deadline: EXPIRE_AFTER
        });
    }

    function test_reduceOnly_Reverts_LongIncrease() public {
        int256 pre = position(perp, posIds.taker1).delta.amount0();
        vm.expectRevert(Errors.ReduceOnlyViolated.selector);
        vm.prank(users.taker1);
        perp.adjustTaker(_adjust(posIds.taker1, 0, 0.1e6, true, MAX_AMT1_IN));
        assertEq(position(perp, posIds.taker1).delta.amount0(), pre);
    }

    function test_reduceOnly_Reverts_ShortIncrease() public {
        int256 pre = position(perp, posIds.taker2).delta.amount0();
        vm.expectRevert(Errors.ReduceOnlyViolated.selector);
        vm.prank(users.taker2);
        perp.adjustTaker(_adjust(posIds.taker2, 0, -0.1e6, true, MIN_AMT1_OUT));
        assertEq(position(perp, posIds.taker2).delta.amount0(), pre);
    }

    function test_reduceOnly_Reverts_LongToShort() public {
        int256 pre = position(perp, posIds.taker1).delta.amount0();
        vm.expectRevert(Errors.ReduceOnlyViolated.selector);
        vm.prank(users.taker1);
        perp.adjustTaker(_adjust(posIds.taker1, 0, -(pre * 2), true, MIN_AMT1_OUT));
        assertEq(position(perp, posIds.taker1).delta.amount0(), pre);
    }

    function test_reduceOnly_Reverts_ShortToLong() public {
        int256 pre = position(perp, posIds.taker2).delta.amount0();
        vm.expectRevert(Errors.ReduceOnlyViolated.selector);
        vm.prank(users.taker2);
        perp.adjustTaker(_adjust(posIds.taker2, 0, -(pre * 2), true, MAX_AMT1_IN));
        assertEq(position(perp, posIds.taker2).delta.amount0(), pre);
    }

    function test_reduceOnly_Reverts_StaleCloseAfterPartialLiq() public {
        FlatMarginRatios highLiq = new FlatMarginRatios(1e6, 0.9e6, 0.8e6, 0.1e6, 0.6e6, 0.02e6);
        vm.prank(address(marketGovernor));
        perp.setMarginRatiosModule(highLiq);

        uint256 posId = openTaker(taker1Params());

        int256 size = position(perp, posId).delta.amount0();
        uint128 partialAmt = uint128(uint256(size) / 2);
        vm.prank(users.liquidator);
        perp.liquidateTaker(posId, users.liquidationFeeRecipient, partialAmt);

        int256 remaining = position(perp, posId).delta.amount0();
        assertEq(remaining, size - int256(uint256(partialAmt)));

        uint40 lastTouch = perp.rates().lastTouch;
        OpenInterest memory oiBefore = perp.openInterest();
        (int24 tick, uint160 sqrtPrice,, uint128 poolLiq) = perp.poolState();
        uint256 usdcHolder = USDC.balanceOf(users.taker1);
        uint256 usdcPerp = USDC.balanceOf(address(perp));
        uint256 usdcLiq = USDC.balanceOf(users.liquidationFeeRecipient);

        vm.expectRevert(Errors.ReduceOnlyViolated.selector);
        vm.prank(users.taker1);
        perp.adjustTaker(_adjust(posId, 0, -size, true, MIN_AMT1_OUT));

        assertEq(perp.rates().lastTouch, lastTouch);
        OpenInterest memory oiAfter = perp.openInterest();
        assertEq(oiAfter.long, oiBefore.long);
        assertEq(oiAfter.short, oiBefore.short);
        (int24 tickAfter, uint160 sqrtAfter,, uint128 poolLiqAfter) = perp.poolState();
        assertEq(tickAfter, tick);
        assertEq(sqrtAfter, sqrtPrice);
        assertEq(poolLiqAfter, poolLiq);
        assertEq(USDC.balanceOf(users.taker1), usdcHolder);
        assertEq(USDC.balanceOf(address(perp)), usdcPerp);
        assertEq(USDC.balanceOf(users.liquidationFeeRecipient), usdcLiq);
        assertEq(position(perp, posId).delta.amount0(), remaining);
    }

    function test_reduceOnly_LongSameSideReduce() public {
        int256 pre = position(perp, posIds.taker1).delta.amount0();
        vm.prank(users.taker1);
        perp.adjustTaker(_adjust(posIds.taker1, 0, -pre / 2, true, MIN_AMT1_OUT));
        assertEq(position(perp, posIds.taker1).delta.amount0(), pre - pre / 2);
    }

    function test_reduceOnly_ShortSameSideReduce() public {
        int256 pre = position(perp, posIds.taker2).delta.amount0();
        vm.prank(users.taker2);
        perp.adjustTaker(_adjust(posIds.taker2, 0, -pre / 2, true, MAX_AMT1_IN));
        assertEq(position(perp, posIds.taker2).delta.amount0(), pre - pre / 2);
    }

    function test_reduceOnly_LongExactCloseClearsOwner() public {
        int256 pre = position(perp, posIds.taker1).delta.amount0();
        vm.prank(users.taker1);
        perp.adjustTaker(_adjust(posIds.taker1, 0, -pre, true, MIN_AMT1_OUT));
        assertEq(position(perp, posIds.taker1).delta.amount0(), 0);
        assertEq(perp.positionOwner(posIds.taker1), address(0));
    }

    function test_reduceOnly_ShortExactCloseClearsOwner() public {
        int256 pre = position(perp, posIds.taker2).delta.amount0();
        vm.prank(users.taker2);
        perp.adjustTaker(_adjust(posIds.taker2, 0, -pre, true, MAX_AMT1_IN));
        assertEq(position(perp, posIds.taker2).delta.amount0(), 0);
        assertEq(perp.positionOwner(posIds.taker2), address(0));
    }

    function test_reduceOnly_LongMarginOnlySucceeds() public {
        int256 pre = position(perp, posIds.taker1).delta.amount0();
        uint128 marginBefore = position(perp, posIds.taker1).margin;
        deal(USDC, users.taker1, 1e6);
        vm.prank(users.taker1);
        perp.adjustTaker(_adjust(posIds.taker1, 1e6, 0, true, 0));
        assertEq(position(perp, posIds.taker1).delta.amount0(), pre);
        assertEq(position(perp, posIds.taker1).margin, marginBefore + 1e6);
    }

    function test_reduceOnly_ShortMarginOnlySucceeds() public {
        int256 pre = position(perp, posIds.taker2).delta.amount0();
        uint128 marginBefore = position(perp, posIds.taker2).margin;
        deal(USDC, users.taker2, 1e6);
        vm.prank(users.taker2);
        perp.adjustTaker(_adjust(posIds.taker2, 1e6, 0, true, 0));
        assertEq(position(perp, posIds.taker2).delta.amount0(), pre);
        assertEq(position(perp, posIds.taker2).margin, marginBefore + 1e6);
    }

    function test_reduceOnly_LongReduceWithMarginTopUp() public {
        int256 pre = position(perp, posIds.taker1).delta.amount0();
        uint128 marginBefore = position(perp, posIds.taker1).margin;
        deal(USDC, users.taker1, 1e6);
        vm.prank(users.taker1);
        perp.adjustTaker(_adjust(posIds.taker1, 1e6, -pre / 2, true, MIN_AMT1_OUT));
        assertEq(position(perp, posIds.taker1).delta.amount0(), pre - pre / 2);
        assertGt(position(perp, posIds.taker1).margin, marginBefore);
    }

    function test_reduceOnlyFalse_IncreaseAndFlipSucceed() public {
        vm.prank(users.taker1);
        perp.adjustTaker(_adjust(posIds.taker1, 0, 0.1e6, false, MAX_AMT1_IN));
        assertEq(position(perp, posIds.taker1).delta.amount0(), TAKER_1_PERP_DELTA + 0.1e6);

        int256 pre = position(perp, posIds.taker2).delta.amount0();
        vm.prank(users.taker2);
        perp.adjustTaker(_adjust(posIds.taker2, 0, -(pre * 2), false, MAX_AMT1_IN));
        assertEq(position(perp, posIds.taker2).delta.amount0(), -pre);
    }
}
