// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { toBalanceDelta } from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import { LiquidityAmounts as LiqAmts } from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady/src/utils/SafeCastLib.sol";
import { INT_Q96, Q96, Q192, E6, MIN_TICK, MAX_TICK, TICK_SPACING } from "src/libraries/Constants.sol";
import { PerpLogic } from "src/libraries/PerpLogic.sol";
import { SignedFixedPointMathLib } from "src/libraries/SignedFixedPointMathLib.sol";
import { Cumulatives, Maker, MakerFunding, Position, Taker } from "src/libraries/Structs.sol";
import { Defaults } from "./../../utils/Defaults.sol";

contract PerpLogicFundingMathFuzzTest is Test {
    using SignedFixedPointMathLib for int256;

    // Happy paths

    /// @dev The combined within-range checkpoint settles bit-for-bit like separate `within` and `divSqrtPriceWithin`
    /// checkpoints: the subtraction folded into the checkpoint is an exact integer product.
    function testFuzz_makerFundingAccrued_MatchesSeparateWithinCheckpoints(
        int256 lastBelowX96,
        int256 nowBelowX96,
        int256 lastWithinX96,
        int256 nowWithinX96,
        int256 lastDivSqrtPriceWithinX192,
        int256 nowDivSqrtPriceWithinX192,
        uint128 liquidity,
        int24 lowerTick,
        int24 upperTick
    )
        public
        pure
    {
        int256 limit = int256(1) << 140;
        lastBelowX96 = bound(lastBelowX96, -limit, limit);
        nowBelowX96 = bound(nowBelowX96, -limit, limit);
        lastWithinX96 = bound(lastWithinX96, -limit, limit);
        nowWithinX96 = bound(nowWithinX96, -limit, limit);
        lastDivSqrtPriceWithinX192 = bound(lastDivSqrtPriceWithinX192, -limit, limit);
        nowDivSqrtPriceWithinX192 = bound(nowDivSqrtPriceWithinX192, -limit, limit);
        lowerTick = int24(bound(lowerTick, MIN_TICK, MAX_TICK - 1));
        upperTick = int24(bound(upperTick, lowerTick + 1, MAX_TICK));
        uint160 sqrtPriceLower = TickMath.getSqrtPriceAtTick(lowerTick);
        uint160 sqrtPriceUpper = TickMath.getSqrtPriceAtTick(upperTick);
        int256 inverseSqrtUpper = int256(Q192 / sqrtPriceUpper);

        Cumulatives memory cumls;
        Position memory pos;
        Maker memory maker;
        maker.liquidity = liquidity;
        maker.lastCumlFunding =
            MakerFunding(lastBelowX96, lastDivSqrtPriceWithinX192 - lastWithinX96 * inverseSqrtUpper);
        MakerFunding memory makerFunding =
            MakerFunding(nowBelowX96, nowDivSqrtPriceWithinX192 - nowWithinX96 * inverseSqrtUpper);

        int256 perpAmtBelowX96 = int256(uint256(liquidity)) * (int256(Q192 / sqrtPriceLower) - inverseSqrtUpper);
        int256 fundingBelow = perpAmtBelowX96.sFullMulDiv(nowBelowX96 - lastBelowX96, Q192, true);
        int256 fundingDivSqrtUpperX192 = (nowWithinX96 - lastWithinX96).sFullMulDiv(inverseSqrtUpper, 1, false);
        int256 fundingWithin = int256(uint256(liquidity))
            .sFullMulDiv((nowDivSqrtPriceWithinX192 - lastDivSqrtPriceWithinX192) - fundingDivSqrtUpperX192, Q192, true);

        assertEq(
            PerpLogic.makerFundingAccrued(cumls, pos, maker, makerFunding, sqrtPriceLower, sqrtPriceUpper),
            fundingBelow + fundingWithin,
            "combined checkpoint must match the separate within and divSqrtPriceWithin checkpoints"
        );
    }

    function testFuzz_takerFeesAccrued_FundingMatchesQ96BaseLedger(
        int128 perpBalance,
        int256 cumlFundingDeltaX96
    )
        public
        pure
    {
        cumlFundingDeltaX96 = bound(cumlFundingDeltaX96, -(int256(1) << 140), int256(1) << 140);
        int256 fundingBaseX96 = int256(perpBalance) * INT_Q96;

        assertEq(
            _takerFunding(perpBalance, cumlFundingDeltaX96), fundingBaseX96.sFullMulDiv(cumlFundingDeltaX96, Q192, true)
        );
    }

    // Helpers

    /// @dev Funding a taker settles with a zero checkpoint and no utilization accrued.
    function _takerFunding(int128 perpBalance, int256 cumlFundingDeltaX96) internal pure returns (int256 funding) {
        Cumulatives memory cumls;
        cumls.fundingX96 = cumlFundingDeltaX96;
        Taker memory taker;
        Position memory pos;
        pos.delta = toBalanceDelta(perpBalance, 0);
        (, funding,) = PerpLogic.takerFeesAccrued(cumls, taker, pos);
    }
}

contract PerpLogicMathFuzzTest is Defaults {
    using SafeCastLib for *;
    using FixedPointMathLib for uint256;

    uint256 internal constant MAX_INT128 = uint256(uint128(type(int128).max));
    uint256 internal constant MAX_UINT128 = type(uint128).max;
    /// @dev A spacing-aligned tick near the default $50 index, around which the maker ranges are centred.
    int24 internal constant CENTER_TICK = 39_120;

    // Happy paths

    function testFuzz_isHealthy_ZeroPosValUsesOneDenominatorForPositiveEquity(
        uint256 equity,
        uint24 refMr
    )
        public
        pure
    {
        equity = bound(equity, 1, MAX_INT128);
        bool healthy = PerpLogic.isHealthy(int256(equity), 0, refMr);
        bool expected = equity * E6 >= refMr;
        assertEq(healthy, expected, "zero posVal should use denominator 1");
    }

    function testFuzz_isHealthy_ZeroPosValAndZeroEquityReturnsTrueOnlyAtRefZero(uint24 refMr) public pure {
        bool healthy = PerpLogic.isHealthy(int256(0), 0, refMr);
        if (refMr == 0) assertTrue(healthy, "zero refMr is satisfied by anything");
        else assertFalse(healthy, "non-zero refMr cannot be satisfied with zero equity");
    }

    function testFuzz_isHealthy_NegativeEquityNeverHealthy(uint256 negEq, uint256 posVal, uint24 refMr) public pure {
        negEq = bound(negEq, 1, MAX_INT128);
        posVal = bound(posVal, 1, MAX_UINT128);
        refMr = uint24(bound(uint256(refMr), 1, type(uint24).max));
        bool healthy = PerpLogic.isHealthy(-int256(negEq), posVal, refMr);
        assertFalse(healthy, "negative equity must never be healthy when refMr > 0");
    }

    function testFuzz_isHealthy_ZeroEquityHealthyOnlyAtRefZero(uint256 posVal, uint24 refMr) public pure {
        posVal = bound(posVal, 1, MAX_UINT128);
        bool healthy = PerpLogic.isHealthy(int256(0), posVal, refMr);
        if (refMr == 0) assertTrue(healthy, "zero refMr means anything is healthy");
        else assertFalse(healthy, "zero equity cannot satisfy positive refMr");
    }

    function testFuzz_isHealthy_MonotoneInEquity(
        uint256 eqLow,
        uint256 eqBump,
        uint256 posVal,
        uint24 refMr
    )
        public
        pure
    {
        eqLow = bound(eqLow, 0, MAX_INT128 / 2);
        eqBump = bound(eqBump, 0, MAX_INT128 / 2);
        posVal = bound(posVal, 1, MAX_UINT128);

        bool lo = PerpLogic.isHealthy(int256(eqLow), posVal, refMr);
        bool hi = PerpLogic.isHealthy(int256(eqLow + eqBump), posVal, refMr);

        if (lo) assertTrue(hi, "isHealthy must be monotone-increasing in equity");
    }

    function testFuzz_isHealthy_MonotoneInPosVal(
        uint256 equity,
        uint256 posValLow,
        uint256 posValBump,
        uint24 refMr
    )
        public
        pure
    {
        equity = bound(equity, 0, MAX_INT128);
        posValLow = bound(posValLow, 1, MAX_UINT128 / 2);
        posValBump = bound(posValBump, 0, MAX_UINT128 / 2);

        uint256 posValHigh = posValLow + posValBump;
        bool lo = PerpLogic.isHealthy(int256(equity), posValLow, refMr);
        bool hi = PerpLogic.isHealthy(int256(equity), posValHigh, refMr);

        if (hi) assertTrue(lo, "isHealthy must be monotone-decreasing in posVal");
    }

    function testFuzz_valPnl_PosValIsAbsPerpValue(int128 amt0, int128 amt1, uint256 markP) public pure {
        markP = bound(markP, 0, MAX_UINT128);
        (uint256 posVal,) = PerpLogic.valPnl(toBalanceDelta(amt0, amt1), markP);
        uint256 absA0 = uint256(amt0 < 0 ? -int256(amt0) : int256(amt0));
        uint256 expected = (absA0 * markP) / Q96;
        assertEq(posVal, expected, "posVal must equal |amt0| * markP / Q96");
    }

    function testFuzz_valPnl_ZeroDeltaProducesZero(uint256 markP) public pure {
        markP = bound(markP, 0, MAX_UINT128);
        (uint256 posVal, int256 pnl) = PerpLogic.valPnl(toBalanceDelta(0, 0), markP);
        assertEq(posVal, 0, "posVal of zero delta must be zero");
        assertEq(pnl, int256(0), "pnl of zero delta must be zero");
    }

    function testFuzz_calcCapacityX64_ZeroLiquidityProducesZero(uint160 sqrtAmm) public pure {
        uint160 sqrtL = TickMath.getSqrtPriceAtTick(0);
        uint160 sqrtU = TickMath.getSqrtPriceAtTick(60);
        sqrtAmm = uint160(
            bound(
                uint256(sqrtAmm),
                uint256(TickMath.getSqrtPriceAtTick(MIN_TICK)),
                uint256(TickMath.getSqrtPriceAtTick(MAX_TICK))
            )
        );
        (uint256 longX64, uint256 shortX64) = PerpLogic.calcCapacityX64(sqrtAmm, sqrtL, sqrtU, 0);
        assertEq(longX64, 0);
        assertEq(shortX64, 0);
    }

    function testFuzz_calcCapacityX64_AboveRangeNoLong(uint128 liquidity) public pure {
        liquidity = uint128(bound(uint256(liquidity), 1e9, 1e18));
        int24 tickLower = 100;
        int24 tickUpper = 200;
        uint160 sqrtL = TickMath.getSqrtPriceAtTick(tickLower);
        uint160 sqrtU = TickMath.getSqrtPriceAtTick(tickUpper);
        uint160 sqrtAmm = TickMath.getSqrtPriceAtTick(tickUpper + 1);
        (uint256 longX64, uint256 shortX64) = PerpLogic.calcCapacityX64(sqrtAmm, sqrtL, sqrtU, liquidity);
        assertEq(longX64, 0, "long capacity must be zero when price is above range");
        assertGt(shortX64, 0, "short capacity must stay positive when price is above range");
    }

    function testFuzz_calcCapacityX64_BelowRangeNoShort(uint128 liquidity) public pure {
        liquidity = uint128(bound(uint256(liquidity), 1e9, 1e18));
        int24 tickLower = 100;
        int24 tickUpper = 200;
        uint160 sqrtL = TickMath.getSqrtPriceAtTick(tickLower);
        uint160 sqrtU = TickMath.getSqrtPriceAtTick(tickUpper);
        uint160 sqrtAmm = TickMath.getSqrtPriceAtTick(tickLower - 1);
        (uint256 longX64, uint256 shortX64) = PerpLogic.calcCapacityX64(sqrtAmm, sqrtL, sqrtU, liquidity);
        assertEq(shortX64, 0, "short capacity must be zero when price is below range");
        assertGt(longX64, 0, "long capacity must stay positive when price is below range");
    }

    function testFuzz_calcCapacityX64_InRangeBothSidesPositive(uint128 liquidity) public pure {
        liquidity = uint128(bound(uint256(liquidity), 1e9, 1e18));
        int24 tickLower = 100;
        int24 tickUpper = 200;
        uint160 sqrtL = TickMath.getSqrtPriceAtTick(tickLower);
        uint160 sqrtU = TickMath.getSqrtPriceAtTick(tickUpper);
        uint160 sqrtAmm = TickMath.getSqrtPriceAtTick(150);
        (uint256 longX64, uint256 shortX64) = PerpLogic.calcCapacityX64(sqrtAmm, sqrtL, sqrtU, liquidity);
        assertGt(longX64, 0, "in-range should produce positive long capacity");
        assertGt(shortX64, 0, "in-range should produce positive short capacity");
    }

    /// @dev Splitting a removal at a fixed mark cannot increase its fee beyond per-call fee flooring.
    function testFuzz_makerMarkLiqFeeBase_SplitFeeDoesNotExceedOneShot(
        uint256 markPrice,
        uint8 widthSeed,
        uint128 liquidity,
        uint128 total,
        uint128 first,
        uint128 residual
    )
        public
        pure
    {
        int24 halfWidth = int24(uint24(bound(uint256(widthSeed), 1, 128))) * TICK_SPACING;
        liquidity = uint128(bound(uint256(liquidity), 2, 1_000_000_000_000));
        total = uint128(bound(uint256(total), 2, liquidity));
        first = uint128(bound(uint256(first), 1, total - 1));
        residual = uint128(bound(uint256(residual), 1, 1_000_000_000_000));

        uint160 sqrtPriceLower = TickMath.getSqrtPriceAtTick(CENTER_TICK - halfWidth);
        uint160 sqrtPriceUpper = TickMath.getSqrtPriceAtTick(CENTER_TICK + halfWidth);
        markPrice = _fuzzMark(markPrice, sqrtPriceLower, sqrtPriceUpper);

        // The first removal settles at the clamped mark, the same price the fee base values inventory at.
        uint160 sqrtMark = uint160(markPrice.mulSqrt(Q96).clamp(sqrtPriceLower, sqrtPriceUpper));
        (uint256 firstPerps, uint256 firstUsd) =
            LiqAmts.getAmountsForLiquidity(sqrtMark, sqrtPriceLower, sqrtPriceUpper, first);

        uint256 splitFee = PerpLogic.makerMarkLiqFeeBase(
                toBalanceDelta(int128(residual), 0), sqrtPriceLower, sqrtPriceUpper, liquidity, first, markPrice
            ).fullMulDiv(LIQ_FEE, E6);
        splitFee += PerpLogic.makerMarkLiqFeeBase(
                toBalanceDelta(int128(residual) + firstPerps.toInt128(), firstUsd.toInt128()),
                sqrtPriceLower,
                sqrtPriceUpper,
                liquidity - first,
                total - first,
                markPrice
            ).fullMulDiv(LIQ_FEE, E6);

        uint256 oneShotFee = PerpLogic.makerMarkLiqFeeBase(
                toBalanceDelta(int128(residual), 0), sqrtPriceLower, sqrtPriceUpper, liquidity, total, markPrice
            ).fullMulDiv(LIQ_FEE, E6);

        assertLe(splitFee, oneShotFee + 2, "split fee exceeds one-shot fee");
    }

    /// @dev At a fixed mark a pool move raises a maker's value by at most what it raises its PnL. PnL is lowest with
    /// the pool at the mark, so no trade can push health below its at-mark level while that level is at most 100%.
    /// Valuing only the uncovered short broke this: a buy through the range raised it at first order, PnL at second.
    function testFuzz_makerValPnl_PoolMoveRaisesValueNoMoreThanPnl(
        int128 amt0,
        int128 amt1,
        uint16 lowerSeed,
        uint16 widthSeed,
        uint128 liquidity,
        uint256 markPrice,
        uint256 fromSeed,
        uint256 toSeed
    )
        public
        pure
    {
        (uint160 sqrtL, uint160 sqrtU) = _fuzzRange(lowerSeed, widthSeed);
        amt0 = int128(bound(int256(amt0), -1e24, 1e24));
        amt1 = int128(bound(int256(amt1), -1e24, 1e24));
        liquidity = uint128(bound(uint256(liquidity), 1, 1e18));
        markPrice = _fuzzMark(markPrice, sqrtL, sqrtU);
        uint160 from = _nearRange(fromSeed, sqrtL, sqrtU);
        uint160 to = _nearRange(toSeed, sqrtL, sqrtU);

        (uint256 valFrom, int256 pnlFrom) =
            PerpLogic.valPnl(toBalanceDelta(amt0, amt1), from, sqrtL, sqrtU, liquidity, markPrice);
        (uint256 valTo, int256 pnlTo) =
            PerpLogic.valPnl(toBalanceDelta(amt0, amt1), to, sqrtL, sqrtU, liquidity, markPrice);
        uint256 pnlGain = pnlTo > pnlFrom ? uint256(pnlTo - pnlFrom) : 0;
        assertLe(valTo, valFrom + pnlGain, "a pool move raised maker value beyond its pnl");
    }

    /// @dev Liquidity a short maker adds deposits perps it then owes, so its value rises by at least their notional at
    /// mark: an add against earlier sales can never ride on the existing requirement.
    function testFuzz_makerValPnl_ShortMakerAddRaisesValueByDepositedPerps(
        uint128 perpDebt,
        int128 amt1,
        uint16 lowerSeed,
        uint16 widthSeed,
        uint128 liquidity,
        uint128 added,
        uint256 markPrice,
        uint256 ammSeed
    )
        public
        pure
    {
        (uint160 sqrtL, uint160 sqrtU) = _fuzzRange(lowerSeed, widthSeed);
        perpDebt = uint128(bound(uint256(perpDebt), 0, 1e24));
        int128 amt0 = -int128(perpDebt);
        amt1 = int128(bound(int256(amt1), -1e24, 1e24));
        liquidity = uint128(bound(uint256(liquidity), 1, 1e18));
        added = uint128(bound(uint256(added), 1, 1e18));
        markPrice = _fuzzMark(markPrice, sqrtL, sqrtU);
        uint160 sqrtAmm = _nearRange(ammSeed, sqrtL, sqrtU);

        (uint256 valBefore,) = PerpLogic.valPnl(toBalanceDelta(amt0, amt1), sqrtAmm, sqrtL, sqrtU, liquidity, markPrice);
        (uint256 perps, uint256 usd) = LiqAmts.getAmountsForLiquidity(sqrtAmm, sqrtL, sqrtU, added);
        (uint256 valAfter,) = PerpLogic.valPnl(
            toBalanceDelta(amt0 - perps.toInt128(), amt1 - usd.toInt128()),
            sqrtAmm,
            sqrtL,
            sqrtU,
            liquidity + added,
            markPrice
        );
        assertGe(valAfter, valBefore + perps.fullMulDiv(markPrice, Q96), "the add did not raise value by its deposit");
    }

    /// @dev The health denominator stays inside the position's balance sheet at mark: a short maker counts at least its
    /// perp debt, and no maker counts more than the larger of its assets and its liabilities. Valuing a range's future
    /// perps at the current mark (a range below the price, still all USD) would break that cap.
    function testFuzz_makerValPnl_ValueWithinBalanceSheet(
        int128 amt0,
        int128 amt1,
        uint16 lowerSeed,
        uint16 widthSeed,
        uint128 liquidity,
        uint256 markPrice,
        uint256 ammSeed
    )
        public
        pure
    {
        (uint160 sqrtL, uint160 sqrtU) = _fuzzRange(lowerSeed, widthSeed);
        amt0 = int128(bound(int256(amt0), -1e24, 1e24));
        amt1 = int128(bound(int256(amt1), -1e24, 1e24));
        liquidity = uint128(bound(uint256(liquidity), 1, 1e18));
        markPrice = _fuzzMark(markPrice, sqrtL, sqrtU);
        uint160 sqrtAmm = _nearRange(ammSeed, sqrtL, sqrtU);

        (uint256 value,) = PerpLogic.valPnl(toBalanceDelta(amt0, amt1), sqrtAmm, sqrtL, sqrtU, liquidity, markPrice);
        (uint256 perps, uint256 usd) = LiqAmts.getAmountsForLiquidity(sqrtAmm, sqrtL, sqrtU, liquidity);
        uint256 inventory = perps.fullMulDiv(markPrice, Q96) + usd;
        uint256 perpLeg = uint256(amt0 < 0 ? -int256(amt0) : int256(amt0)).fullMulDiv(markPrice, Q96);
        uint256 usdLeg = uint256(amt1 < 0 ? -int256(amt1) : int256(amt1));
        uint256 assets = inventory + (amt0 > 0 ? perpLeg : 0) + (amt1 > 0 ? usdLeg : 0);
        uint256 liabilities = (amt0 < 0 ? perpLeg : 0) + (amt1 < 0 ? usdLeg : 0);

        assertGe(value, inventory, "value below the range inventory");
        if (amt0 < 0) assertGe(value, perpLeg, "value below the perp debt");
        assertLe(value, assets.max(liabilities), "value above the balance sheet");
    }

    // Helpers

    function _fuzzRange(uint16 lowerSeed, uint16 widthSeed) internal pure returns (uint160 sqrtL, uint160 sqrtU) {
        int24 lower = int24(int256(bound(uint256(lowerSeed), 0, 2000))) * TICK_SPACING - 30_000;
        int24 upper = lower + int24(int256(bound(uint256(widthSeed), 1, 1000))) * TICK_SPACING;
        (sqrtL, sqrtU) = (TickMath.getSqrtPriceAtTick(lower), TickMath.getSqrtPriceAtTick(upper));
    }

    /// @dev A sqrt price from half the range's lower bound to twice its upper bound: below, inside, or above it.
    function _nearRange(uint256 seed, uint160 sqrtL, uint160 sqrtU) internal pure returns (uint160) {
        return uint160(bound(seed, sqrtL / 2, uint256(sqrtU) * 2));
    }

    function _fuzzMark(uint256 sqrtMark, uint160 sqrtL, uint160 sqrtU) internal pure returns (uint256) {
        sqrtMark = _nearRange(sqrtMark, sqrtL, sqrtU);
        return sqrtMark.fullMulDiv(sqrtMark, Q96);
    }
}
