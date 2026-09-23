// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "src/Perp.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import "src/libraries/Structs.sol";
import {FlatMarginRatios} from "../../utils/PerpTestModules.sol";

contract ReduceOnlyTest is Base {
    using SafeTransferLib for address;

    Perp public perp;
    uint256 public longPosId;
    uint256 public shortPosId;

    function setUp() public override {
        super.setUp();
        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
            )
        );

        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(perp), MAKER_1_MARGIN);
        perp.openMaker(maker1Params);
        vm.stopPrank();

        deal(USDC, MAKER_2_OPENER, MAKER_2_MARGIN);
        vm.startPrank(MAKER_2_OPENER);
        USDC.safeApprove(address(perp), MAKER_2_MARGIN);
        perp.openMaker(maker2Params);
        vm.stopPrank();

        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        longPosId = perp.openTaker(taker1Params);
        vm.stopPrank();

        deal(USDC, TAKER_2_OPENER, TAKER_2_MARGIN);
        vm.startPrank(TAKER_2_OPENER);
        USDC.safeApprove(address(perp), TAKER_2_MARGIN);
        shortPosId = perp.openTaker(taker2Params);
        vm.stopPrank();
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

    function test_reduceOnly_LongSameSideReduce() public {
        int256 pre = position(perp, longPosId).delta.amount0();
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(_adjust(longPosId, 0, -pre / 2, true, MIN_AMT1_OUT));
        assertEq(position(perp, longPosId).delta.amount0(), pre - pre / 2);
    }

    function test_reduceOnly_ShortSameSideReduce() public {
        int256 pre = position(perp, shortPosId).delta.amount0();
        vm.prank(TAKER_2_HOLDER);
        perp.adjustTaker(_adjust(shortPosId, 0, -pre / 2, true, MAX_AMT1_IN));
        assertEq(position(perp, shortPosId).delta.amount0(), pre - pre / 2);
    }

    function test_reduceOnly_LongExactCloseClearsOwner() public {
        int256 pre = position(perp, longPosId).delta.amount0();
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(_adjust(longPosId, 0, -pre, true, MIN_AMT1_OUT));
        assertEq(position(perp, longPosId).delta.amount0(), 0);
        assertEq(perp.positionOwner(longPosId), address(0));
    }

    function test_reduceOnly_ShortExactCloseClearsOwner() public {
        int256 pre = position(perp, shortPosId).delta.amount0();
        vm.prank(TAKER_2_HOLDER);
        perp.adjustTaker(_adjust(shortPosId, 0, -pre, true, MAX_AMT1_IN));
        assertEq(position(perp, shortPosId).delta.amount0(), 0);
        assertEq(perp.positionOwner(shortPosId), address(0));
    }

    function test_reduceOnly_LongIncreaseReverts() public {
        int256 pre = position(perp, longPosId).delta.amount0();
        vm.expectRevert(Errors.ReduceOnlyViolated.selector);
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(_adjust(longPosId, 0, 0.1e6, true, MAX_AMT1_IN));
        assertEq(position(perp, longPosId).delta.amount0(), pre);
    }

    function test_reduceOnly_ShortIncreaseReverts() public {
        int256 pre = position(perp, shortPosId).delta.amount0();
        vm.expectRevert(Errors.ReduceOnlyViolated.selector);
        vm.prank(TAKER_2_HOLDER);
        perp.adjustTaker(_adjust(shortPosId, 0, -0.1e6, true, MIN_AMT1_OUT));
        assertEq(position(perp, shortPosId).delta.amount0(), pre);
    }

    function test_reduceOnly_LongToShortReverts() public {
        int256 pre = position(perp, longPosId).delta.amount0();
        vm.expectRevert(Errors.ReduceOnlyViolated.selector);
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(_adjust(longPosId, 0, -(pre * 2), true, MIN_AMT1_OUT));
        assertEq(position(perp, longPosId).delta.amount0(), pre);
    }

    function test_reduceOnly_ShortToLongReverts() public {
        int256 pre = position(perp, shortPosId).delta.amount0();
        vm.expectRevert(Errors.ReduceOnlyViolated.selector);
        vm.prank(TAKER_2_HOLDER);
        perp.adjustTaker(_adjust(shortPosId, 0, -(pre * 2), true, MAX_AMT1_IN));
        assertEq(position(perp, shortPosId).delta.amount0(), pre);
    }

    function test_reduceOnly_LongMarginOnlySucceeds() public {
        int256 pre = position(perp, longPosId).delta.amount0();
        uint128 marginBefore = position(perp, longPosId).margin;
        deal(USDC, TAKER_1_HOLDER, 1e6);
        vm.startPrank(TAKER_1_HOLDER);
        USDC.safeApprove(address(perp), 1e6);
        perp.adjustTaker(_adjust(longPosId, 1e6, 0, true, 0));
        vm.stopPrank();
        assertEq(position(perp, longPosId).delta.amount0(), pre);
        assertEq(position(perp, longPosId).margin, marginBefore + 1e6);
    }

    function test_reduceOnly_ShortMarginOnlySucceeds() public {
        int256 pre = position(perp, shortPosId).delta.amount0();
        uint128 marginBefore = position(perp, shortPosId).margin;
        deal(USDC, TAKER_2_HOLDER, 1e6);
        vm.startPrank(TAKER_2_HOLDER);
        USDC.safeApprove(address(perp), 1e6);
        perp.adjustTaker(_adjust(shortPosId, 1e6, 0, true, 0));
        vm.stopPrank();
        assertEq(position(perp, shortPosId).delta.amount0(), pre);
        assertEq(position(perp, shortPosId).margin, marginBefore + 1e6);
    }

    function test_reduceOnly_LongReduceWithMarginTopUp() public {
        int256 pre = position(perp, longPosId).delta.amount0();
        uint128 marginBefore = position(perp, longPosId).margin;
        deal(USDC, TAKER_1_HOLDER, 1e6);
        vm.startPrank(TAKER_1_HOLDER);
        USDC.safeApprove(address(perp), 1e6);
        perp.adjustTaker(_adjust(longPosId, 1e6, -pre / 2, true, MIN_AMT1_OUT));
        vm.stopPrank();
        assertEq(position(perp, longPosId).delta.amount0(), pre - pre / 2);
        assertGt(position(perp, longPosId).margin, marginBefore);
    }

    function test_reduceOnlyFalse_IncreaseAndFlipSucceed() public {
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(_adjust(longPosId, 0, 0.1e6, false, MAX_AMT1_IN));
        assertEq(position(perp, longPosId).delta.amount0(), TAKER_1_PERP_DELTA + 0.1e6);

        int256 pre = position(perp, shortPosId).delta.amount0();
        vm.prank(TAKER_2_HOLDER);
        perp.adjustTaker(_adjust(shortPosId, 0, -(pre * 2), false, MAX_AMT1_IN));
        assertEq(position(perp, shortPosId).delta.amount0(), -pre);
    }

    function test_reduceOnly_StaleCloseAfterPartialLiqReverts() public {
        FlatMarginRatios highLiq = new FlatMarginRatios(1e6, 0.9e6, 0.8e6, 0.1e6, 0.6e6, 0.02e6);
        vm.prank(address(marketGovernor));
        perp.setMarginRatiosModule(highLiq);

        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        uint256 posId = perp.openTaker(taker1Params);
        vm.stopPrank();

        int256 size = position(perp, posId).delta.amount0();
        uint128 partialAmt = uint128(uint256(size) / 2);
        vm.prank(LIQUIDATOR);
        perp.liquidateTaker(posId, LIQUIDATION_FEE_RECIPIENT, partialAmt);

        int256 remaining = position(perp, posId).delta.amount0();
        assertEq(remaining, size - int256(uint256(partialAmt)));

        uint40 lastTouch = perp.rates().lastTouch;
        OpenInterest memory oiBefore = perp.openInterest();
        (int24 tick, uint160 sqrtPrice,, uint128 poolLiq) = perp.poolState();
        uint256 usdcHolder = USDC.balanceOf(TAKER_1_HOLDER);
        uint256 usdcPerp = USDC.balanceOf(address(perp));
        uint256 usdcLiq = USDC.balanceOf(LIQUIDATION_FEE_RECIPIENT);

        vm.expectRevert(Errors.ReduceOnlyViolated.selector);
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(_adjust(posId, 0, -size, true, MIN_AMT1_OUT));

        assertEq(perp.rates().lastTouch, lastTouch);
        OpenInterest memory oiAfter = perp.openInterest();
        assertEq(oiAfter.long, oiBefore.long);
        assertEq(oiAfter.short, oiBefore.short);
        (int24 tickAfter, uint160 sqrtAfter,, uint128 poolLiqAfter) = perp.poolState();
        assertEq(tickAfter, tick);
        assertEq(sqrtAfter, sqrtPrice);
        assertEq(poolLiqAfter, poolLiq);
        assertEq(USDC.balanceOf(TAKER_1_HOLDER), usdcHolder);
        assertEq(USDC.balanceOf(address(perp)), usdcPerp);
        assertEq(USDC.balanceOf(LIQUIDATION_FEE_RECIPIENT), usdcLiq);
        assertEq(position(perp, posId).delta.amount0(), remaining);
    }
}
