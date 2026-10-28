// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { SqrtPriceMath } from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { E6 } from "src/libraries/Constants.sol";
import { Position, PricePair } from "src/libraries/Structs.sol";

import { DynamicSwapFeesTestBase } from "../../utils/DynamicSwapFeesTestBase.sol";

contract DynamicSwapFeesTest is DynamicSwapFeesTestBase {
    using FixedPointMathLib for *;

    uint128 internal constant DUST_LIQUIDITY = 1e6;

    /// @dev A narrow, high-liquidity range fills little volume before the honest range takes over. The honest
    /// fill must use the fee quoted for its own active liquidity, not the JIT-inflated starting liquidity.
    function test_openTaker_JitLiquidityDoesNotDiscountDownstreamFill() public {
        _openMaker(users.maker1, MAKER_2_TICK_LOWER, MAKER_2_TICK_UPPER, HONEST_LIQUIDITY);
        _openMaker(users.maker2, NARROW_TICK_LOWER, BOUNDARY, JIT_LIQUIDITY);

        _assertTwoSegmentBuyFee(HONEST_LIQUIDITY + JIT_LIQUIDITY, HONEST_LIQUIDITY);
    }

    /// @dev A dust range fills little volume before the downstream maker takes over. Its high starting rate
    /// must not be charged on the downstream maker's much larger fill.
    function test_openTaker_DustLiquidityDoesNotOverchargeDownstreamFill() public {
        _openMaker(users.maker1, BOUNDARY, MAKER_2_TICK_UPPER, HONEST_LIQUIDITY);
        _openMaker(users.maker2, NARROW_TICK_LOWER, BOUNDARY, DUST_LIQUIDITY);

        _assertTwoSegmentBuyFee(DUST_LIQUIDITY, HONEST_LIQUIDITY);
    }

    /// @dev The zero-for-one path has the opposite tick-boundary convention from a buy. The rate still switches
    /// when the narrow range stops filling, including when the swap descends through its initialized lower tick.
    function test_openTaker_JitLiquidityDoesNotDiscountDownstreamSell() public {
        uint160 lowerSqrt = TickMath.getSqrtPriceAtTick(NARROW_TICK_LOWER);
        updateBeacon(indexInsideTick(NARROW_TICK_LOWER));

        perp = _createPerp(dynamicFees);
        _openMaker(users.maker1, MAKER_2_TICK_LOWER, MAKER_2_TICK_UPPER, HONEST_LIQUIDITY);
        _openMaker(users.maker2, NARROW_TICK_LOWER, BOUNDARY, JIT_LIQUIDITY);

        (, uint160 beforeSqrt,,) = perp.poolState();
        uint256 takerId = _openTaker(users.taker2, TAKER_2_MARGIN, -TAKER_SIZE);
        (int24 endingTick, uint160 endingSqrt,,) = perp.poolState();
        assertLt(endingTick, NARROW_TICK_LOWER, "trade must leave the starting range");

        uint256 firstVolume =
            SqrtPriceMath.getAmount1Delta(beforeSqrt, lowerSqrt, HONEST_LIQUIDITY + JIT_LIQUIDITY, false);
        uint256 secondVolume = SqrtPriceMath.getAmount1Delta(lowerSqrt, endingSqrt, HONEST_LIQUIDITY, false);
        Position memory taker = perp.positions(takerId);
        assertEq(firstVolume + secondVolume, taker.delta.amount1().abs(), "segment volumes match pool quote");

        (,, uint24 firstRate) = dynamicFees.fees(HONEST_LIQUIDITY + JIT_LIQUIDITY, PricePair(0, 0), PricePair(0, 0));
        (,, uint24 secondRate) = dynamicFees.fees(HONEST_LIQUIDITY, PricePair(0, 0), PricePair(0, 0));
        uint256 expectedFee = firstVolume.fullMulDivUp(firstRate, E6) + secondVolume.fullMulDivUp(secondRate, E6);
        assertEq(TAKER_2_MARGIN - taker.margin, expectedFee, "LP fees follow fill liquidity");
    }

    /// @dev Opens a long that crosses BOUNDARY and asserts each segment pays the LP fee quoted for the liquidity
    /// that filled it: `firstLiquidity` below BOUNDARY and `secondLiquidity` above it.
    function _assertTwoSegmentBuyFee(uint128 firstLiquidity, uint128 secondLiquidity) internal {
        (, uint160 startingSqrt,,) = perp.poolState();
        uint256 takerId = _openTaker(users.taker1, TAKER_1_MARGIN, TAKER_SIZE);
        (int24 endingTick, uint160 endingSqrt,,) = perp.poolState();
        assertGe(endingTick, BOUNDARY, "trade must leave the starting range");

        uint160 boundarySqrt = TickMath.getSqrtPriceAtTick(BOUNDARY);
        uint256 firstVolume = SqrtPriceMath.getAmount1Delta(startingSqrt, boundarySqrt, firstLiquidity, true);
        uint256 secondVolume = SqrtPriceMath.getAmount1Delta(boundarySqrt, endingSqrt, secondLiquidity, true);
        Position memory taker = perp.positions(takerId);
        assertEq(firstVolume + secondVolume, taker.delta.amount1().abs(), "segment volumes match pool quote");

        (,, uint24 firstRate) = dynamicFees.fees(firstLiquidity, PricePair(0, 0), PricePair(0, 0));
        (,, uint24 secondRate) = dynamicFees.fees(secondLiquidity, PricePair(0, 0), PricePair(0, 0));
        uint256 expectedFee = firstVolume.fullMulDivUp(firstRate, E6) + secondVolume.fullMulDivUp(secondRate, E6);
        assertEq(TAKER_1_MARGIN - taker.margin, expectedFee, "LP fees follow fill liquidity");
    }
}
