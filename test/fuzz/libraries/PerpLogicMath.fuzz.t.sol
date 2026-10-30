// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { toBalanceDelta, BalanceDelta } from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import { LiquidityAmounts as LiqAmts } from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady/src/utils/SafeCastLib.sol";
import { Q96, Q192, E6, MIN_TICK, MAX_TICK, TICK_SPACING, Q128 } from "src/libraries/Constants.sol";
import { SignedFixedPointMathLib } from "src/libraries/SignedFixedPointMathLib.sol";
import { Cumulatives, Maker, MakerFunding, Position, Taker } from "src/libraries/Structs.sol";
import { Base } from "../../Base.sol";

contract PerpLogicFundingMathFuzzTest is Base {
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
        view
    {
        {
            int256 limit = int256(1) << 140;
            lastBelowX96 = bound(lastBelowX96, -limit, limit);
            nowBelowX96 = bound(nowBelowX96, -limit, limit);
            lastWithinX96 = bound(lastWithinX96, -limit, limit);
            nowWithinX96 = bound(nowWithinX96, -limit, limit);
            lastDivSqrtPriceWithinX192 = bound(lastDivSqrtPriceWithinX192, -limit, limit);
            nowDivSqrtPriceWithinX192 = bound(nowDivSqrtPriceWithinX192, -limit, limit);
        }
        lowerTick = int24(bound(lowerTick, MIN_TICK, MAX_TICK - 1));
        upperTick = int24(bound(upperTick, lowerTick + 1, MAX_TICK));
        uint160 sqrtPriceLower = TickMath.getSqrtPriceAtTick(lowerTick);
        uint160 sqrtPriceUpper = TickMath.getSqrtPriceAtTick(upperTick);
        int256 inverseSqrtUpper = int256(Q192 / sqrtPriceUpper);
        int256 expected = _separateCheckpointsFunding(
            nowBelowX96 - lastBelowX96,
            nowWithinX96 - lastWithinX96,
            nowDivSqrtPriceWithinX192 - lastDivSqrtPriceWithinX192,
            liquidity,
            sqrtPriceLower,
            inverseSqrtUpper
        );

        Maker memory maker;
        maker.liquidity = liquidity;
        maker.lastCumlFunding.belowX96 = lastBelowX96;
        maker.lastCumlFunding.withinInventoryX192 = lastDivSqrtPriceWithinX192 - lastWithinX96 * inverseSqrtUpper;
        MakerFunding memory makerFunding;
        makerFunding.belowX96 = nowBelowX96;
        makerFunding.withinInventoryX192 = nowDivSqrtPriceWithinX192 - nowWithinX96 * inverseSqrtUpper;
        Cumulatives memory cumls;
        Position memory pos;

        assertEq(
            perp.makerFundingAccrued(cumls, pos, maker, makerFunding, sqrtPriceLower, sqrtPriceUpper),
            expected,
            "combined checkpoint must match the separate within and divSqrtPriceWithin checkpoints"
        );
    }

    function testFuzz_makerFundingAccrued_AllFourTermsMatchIndependentCeilings(
        int32 base,
        uint32 liquidity,
        int128 fundingDelta,
        int128 belowDelta,
        int256 withinDelta,
        int128 correctionDelta,
        int24 lowerTick,
        int24 upperTick
    )
        public
        view
    {
        fundingDelta = int128(bound(fundingDelta, -(int256(1) << 100), int256(1) << 100));
        belowDelta = int128(bound(belowDelta, -(int256(1) << 100), int256(1) << 100));
        withinDelta = bound(withinDelta, -(int256(1) << 200), int256(1) << 200);
        lowerTick = int24(bound(lowerTick, MIN_TICK, MAX_TICK - 1));
        upperTick = int24(bound(upperTick, lowerTick + 1, MAX_TICK));
        uint160 lower = TickMath.getSqrtPriceAtTick(lowerTick);
        uint160 upper = TickMath.getSqrtPriceAtTick(upperTick);

        int256 actual = _fourTermFundingAccrued(
            base, liquidity, fundingDelta, belowDelta, withinDelta, correctionDelta, lower, upper
        );
        int256[4] memory numerators =
            _fourTermNumerators(base, liquidity, fundingDelta, belowDelta, withinDelta, correctionDelta, lower, upper);
        int256 expected = _ceilRatio(numerators[0], Q96) + _ceilRatio(numerators[1], Q192)
            + _ceilRatio(numerators[2], Q192) + _ceilRatio(numerators[3], Q128);
        assertEq(actual, expected, "base, below, within and correction each ceil toward the payer");

        // Every exact numerator fits int256 in this domain, including conversion to the common Q192 scale.
        int256 exactNumerator =
            numerators[0] * int256(Q96) + numerators[1] + numerators[2] + numerators[3] * int256(1 << 64);
        int256 directedError = actual * int256(Q192) - exactNumerator;
        assertGe(directedError, 0, "four-term assessment cannot round toward a receiver");
        assertLt(directedError, 4 * int256(Q192), "less than one USDC atom per independently rounded term");
    }

    /// @dev Keep the full int128 base domain: the product can exceed 256 bits while the quotient fits.
    function testFuzz_takerFeesAccrued_FundingMatchesQ96BaseLedger(
        int128 perpBalance,
        int256 fundingDelta
    )
        public
        view
    {
        fundingDelta = bound(fundingDelta, -(int256(1) << 140), int256(1) << 140);
        Position memory pos;
        pos.delta = toBalanceDelta(perpBalance, 0);
        Cumulatives memory cumls;
        cumls.fundingX96 = fundingDelta;
        Taker memory taker;
        (, int256 funding,) = perp.takerFeesAccrued(cumls, taker, pos);
        int256 fundingBaseX96 = int256(perpBalance) * int256(Q96);
        assertEq(funding, fundingBaseX96.sFullMulDiv(fundingDelta, Q192, true));
    }

    function testFuzz_takerFeesAccrued_MatchesIndependentFundingAndUtilization(
        int64 perpBalance,
        int128 fundingDelta,
        uint128 utilizationDelta
    )
        public
        view
    {
        fundingDelta = int128(bound(fundingDelta, -(int256(1) << 120), int256(1) << 120));
        utilizationDelta = uint128(bound(utilizationDelta, 0, uint256(1) << 120));
        Position memory pos;
        pos.delta = toBalanceDelta(perpBalance, 0);
        pos.lastCumlFundingX96 = 13;
        Taker memory taker;
        taker.lastUtilPaymentsX96 = 17;
        Cumulatives memory cumls;
        cumls.fundingX96 = 13 + int256(fundingDelta);
        cumls.longUtilPaymentsX96 = 17 + uint256(utilizationDelta);
        cumls.shortUtilPaymentsX96 = 17 + uint256(utilizationDelta);
        // A wrong-side read must not be hidden by equal long and short streams.
        if (perpBalance > 0) cumls.shortUtilPaymentsX96 += 7 * Q96;
        else cumls.longUtilPaymentsX96 += 7 * Q96;

        int256 expectedFunding = _ceilRatio(int256(perpBalance) * fundingDelta, Q96);
        uint256 size = uint256(perpBalance < 0 ? -int256(perpBalance) : int256(perpBalance));
        uint256 numerator = size * utilizationDelta;
        uint256 expectedUtil = numerator / Q96 + (numerator % Q96 == 0 ? 0 : 1);
        (int256 total, int256 actualFunding, uint256 actualUtil) = perp.takerFeesAccrued(cumls, taker, pos);
        assertEq(actualFunding, expectedFunding, "signed funding ceiling");
        assertEq(actualUtil, expectedUtil, "selected-side utilization ceiling");
        assertEq(total, expectedFunding + int256(expectedUtil), "both fees assessed exactly once");
    }

    // Helpers

    /// @dev `makerFundingAccrued` for a maker whose base, below, within and correction checkpoints moved by the deltas.
    function _fourTermFundingAccrued(
        int32 base,
        uint32 liquidity,
        int128 fundingDelta,
        int128 belowDelta,
        int256 withinDelta,
        int128 correctionDelta,
        uint160 lower,
        uint160 upper
    )
        internal
        view
        returns (int256)
    {
        Position memory pos;
        pos.delta = toBalanceDelta(base, 0);
        pos.lastCumlFundingX96 = 13;
        Maker memory maker;
        maker.liquidity = liquidity;
        maker.lastCumlFunding = MakerFunding(17, 19);
        maker.lastFundingCorrectionX128 = 23;
        Cumulatives memory cumls;
        cumls.fundingX96 = 13 + int256(fundingDelta);
        cumls.fundingCorrectionX128 = 23 + int256(correctionDelta);
        MakerFunding memory current = MakerFunding(17 + int256(belowDelta), 19 + withinDelta);
        return perp.makerFundingAccrued(cumls, pos, maker, current, lower, upper);
    }

    /// @dev Returns the exact numerators of the four funding terms.
    /// The base uses Q96, below and within use Q192, and the correction uses Q128.
    function _fourTermNumerators(
        int32 base,
        uint32 liquidity,
        int128 fundingDelta,
        int128 belowDelta,
        int256 withinDelta,
        int128 correctionDelta,
        uint160 lower,
        uint160 upper
    )
        internal
        pure
        returns (int256[4] memory numerators)
    {
        numerators[0] = int256(base) * fundingDelta;
        numerators[1] = int256(uint256(liquidity)) * (int256(Q192 / lower) - int256(Q192 / upper)) * belowDelta;
        numerators[2] = int256(uint256(liquidity)) * withinDelta;
        numerators[3] = int256(uint256(liquidity)) * correctionDelta;
    }

    /// @dev Native division truncates toward zero; only a positive remainder needs the ceiling increment.
    function _ceilRatio(int256 numerator, uint256 denominator) internal pure returns (int256 quotient) {
        quotient = numerator / int256(denominator);
        if (numerator > 0 && numerator % int256(denominator) != 0) ++quotient;
    }

    /// @dev Maker funding settled against separate `below`, `within` and `divSqrtPriceWithin` checkpoints, given how
    /// much each checkpoint moved.
    function _separateCheckpointsFunding(
        int256 belowDeltaX96,
        int256 withinDeltaX96,
        int256 divSqrtPriceWithinDeltaX192,
        uint128 liquidity,
        uint160 sqrtPriceLower,
        int256 inverseSqrtUpper
    )
        internal
        pure
        returns (int256)
    {
        int256 perpAmtBelowX96 = int256(uint256(liquidity)) * (int256(Q192 / sqrtPriceLower) - inverseSqrtUpper);
        int256 fundingBelow = perpAmtBelowX96.sFullMulDiv(belowDeltaX96, Q192, true);
        int256 fundingDivSqrtUpperX192 = withinDeltaX96.sFullMulDiv(inverseSqrtUpper, 1, false);
        int256 fundingWithin =
            int256(uint256(liquidity)).sFullMulDiv(divSqrtPriceWithinDeltaX192 - fundingDivSqrtUpperX192, Q192, true);
        return fundingBelow + fundingWithin;
    }
}

contract PerpLogicMathFuzzTest is Base {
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
        view
    {
        equity = bound(equity, 1, MAX_INT128);
        bool healthy = perp.isHealthy(int256(equity), 0, refMr);
        bool expected = equity * E6 >= refMr;
        assertEq(healthy, expected, "zero posVal should use denominator 1");
    }

    function testFuzz_isHealthy_ZeroPosValAndZeroEquityReturnsTrueOnlyAtRefZero(uint24 refMr) public view {
        bool healthy = perp.isHealthy(int256(0), 0, refMr);
        if (refMr == 0) assertTrue(healthy, "zero refMr is satisfied by anything");
        else assertFalse(healthy, "non-zero refMr cannot be satisfied with zero equity");
    }

    function testFuzz_isHealthy_NegativeEquityNeverHealthy(uint256 negEq, uint256 posVal, uint24 refMr) public view {
        negEq = bound(negEq, 1, MAX_INT128);
        posVal = bound(posVal, 1, MAX_UINT128);
        refMr = uint24(bound(uint256(refMr), 1, type(uint24).max));
        bool healthy = perp.isHealthy(-int256(negEq), posVal, refMr);
        assertFalse(healthy, "negative equity must never be healthy when refMr > 0");
    }

    function testFuzz_isHealthy_ZeroEquityHealthyOnlyAtRefZero(uint256 posVal, uint24 refMr) public view {
        posVal = bound(posVal, 1, MAX_UINT128);
        bool healthy = perp.isHealthy(int256(0), posVal, refMr);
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
        view
    {
        eqLow = bound(eqLow, 0, MAX_INT128 / 2);
        eqBump = bound(eqBump, 0, MAX_INT128 / 2);
        posVal = bound(posVal, 1, MAX_UINT128);

        bool lo = perp.isHealthy(int256(eqLow), posVal, refMr);
        bool hi = perp.isHealthy(int256(eqLow + eqBump), posVal, refMr);

        if (lo) assertTrue(hi, "isHealthy must be monotone-increasing in equity");
    }

    function testFuzz_isHealthy_MonotoneInPosVal(
        uint256 equity,
        uint256 posValLow,
        uint256 posValBump,
        uint24 refMr
    )
        public
        view
    {
        equity = bound(equity, 0, MAX_INT128);
        posValLow = bound(posValLow, 1, MAX_UINT128 / 2);
        posValBump = bound(posValBump, 0, MAX_UINT128 / 2);

        uint256 posValHigh = posValLow + posValBump;
        bool lo = perp.isHealthy(int256(equity), posValLow, refMr);
        bool hi = perp.isHealthy(int256(equity), posValHigh, refMr);

        if (hi) assertTrue(lo, "isHealthy must be monotone-decreasing in posVal");
    }

    function testFuzz_valPnl_PosValIsAbsPerpValue(int128 amt0, int128 amt1, uint256 markP) public view {
        markP = bound(markP, 0, MAX_UINT128);
        (uint256 posVal,) = perp.valPnl(toBalanceDelta(amt0, amt1), markP);
        uint256 absA0 = uint256(amt0 < 0 ? -int256(amt0) : int256(amt0));
        uint256 expected = (absA0 * markP) / Q96;
        assertEq(posVal, expected, "posVal must equal |amt0| * markP / Q96");
    }

    function testFuzz_valPnl_ZeroDeltaProducesZero(uint256 markP) public view {
        markP = bound(markP, 0, MAX_UINT128);
        (uint256 posVal, int256 pnl) = perp.valPnl(toBalanceDelta(0, 0), markP);
        assertEq(posVal, 0, "posVal of zero delta must be zero");
        assertEq(pnl, int256(0), "pnl of zero delta must be zero");
    }

    function testFuzz_calcCapacityX64_ZeroLiquidityProducesZero(uint160 sqrtAmm) public view {
        uint160 sqrtL = TickMath.getSqrtPriceAtTick(0);
        uint160 sqrtU = TickMath.getSqrtPriceAtTick(60);
        sqrtAmm = uint160(
            bound(
                uint256(sqrtAmm),
                uint256(TickMath.getSqrtPriceAtTick(MIN_TICK)),
                uint256(TickMath.getSqrtPriceAtTick(MAX_TICK))
            )
        );
        (uint256 longX64, uint256 shortX64) = perp.calcCapacityX64(sqrtAmm, sqrtL, sqrtU, 0);
        assertEq(longX64, 0);
        assertEq(shortX64, 0);
    }

    function testFuzz_calcCapacityX64_AboveRangeNoLong(uint128 liquidity) public view {
        liquidity = uint128(bound(uint256(liquidity), 1e9, 1e18));
        int24 tickLower = 100;
        int24 tickUpper = 200;
        uint160 sqrtL = TickMath.getSqrtPriceAtTick(tickLower);
        uint160 sqrtU = TickMath.getSqrtPriceAtTick(tickUpper);
        uint160 sqrtAmm = TickMath.getSqrtPriceAtTick(tickUpper + 1);
        (uint256 longX64, uint256 shortX64) = perp.calcCapacityX64(sqrtAmm, sqrtL, sqrtU, liquidity);
        assertEq(longX64, 0, "long capacity must be zero when price is above range");
        assertGt(shortX64, 0, "short capacity must stay positive when price is above range");
    }

    function testFuzz_calcCapacityX64_BelowRangeNoShort(uint128 liquidity) public view {
        liquidity = uint128(bound(uint256(liquidity), 1e9, 1e18));
        int24 tickLower = 100;
        int24 tickUpper = 200;
        uint160 sqrtL = TickMath.getSqrtPriceAtTick(tickLower);
        uint160 sqrtU = TickMath.getSqrtPriceAtTick(tickUpper);
        uint160 sqrtAmm = TickMath.getSqrtPriceAtTick(tickLower - 1);
        (uint256 longX64, uint256 shortX64) = perp.calcCapacityX64(sqrtAmm, sqrtL, sqrtU, liquidity);
        assertEq(shortX64, 0, "short capacity must be zero when price is below range");
        assertGt(longX64, 0, "long capacity must stay positive when price is below range");
    }

    function testFuzz_calcCapacityX64_InRangeBothSidesPositive(uint128 liquidity) public view {
        liquidity = uint128(bound(uint256(liquidity), 1e9, 1e18));
        int24 tickLower = 100;
        int24 tickUpper = 200;
        uint160 sqrtL = TickMath.getSqrtPriceAtTick(tickLower);
        uint160 sqrtU = TickMath.getSqrtPriceAtTick(tickUpper);
        uint160 sqrtAmm = TickMath.getSqrtPriceAtTick(150);
        (uint256 longX64, uint256 shortX64) = perp.calcCapacityX64(sqrtAmm, sqrtL, sqrtU, liquidity);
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
        view
    {
        uint160 sqrtPriceLower;
        uint160 sqrtPriceUpper;
        {
            int24 halfWidth = int24(uint24(bound(uint256(widthSeed), 1, 128))) * TICK_SPACING;
            liquidity = uint128(bound(uint256(liquidity), 2, 1_000_000_000_000));
            total = uint128(bound(uint256(total), 2, liquidity));
            first = uint128(bound(uint256(first), 1, total - 1));
            residual = uint128(bound(uint256(residual), 1, 1_000_000_000_000));

            sqrtPriceLower = TickMath.getSqrtPriceAtTick(CENTER_TICK - halfWidth);
            sqrtPriceUpper = TickMath.getSqrtPriceAtTick(CENTER_TICK + halfWidth);
        }
        markPrice = _fuzzMark(markPrice, sqrtPriceLower, sqrtPriceUpper);

        BalanceDelta afterFirst;
        {
            // The first removal settles at the clamped mark, the same price the fee base values inventory at.
            uint160 sqrtMark = uint160(markPrice.mulSqrt(Q96).clamp(sqrtPriceLower, sqrtPriceUpper));
            (uint256 firstPerps, uint256 firstUsd) =
                LiqAmts.getAmountsForLiquidity(sqrtMark, sqrtPriceLower, sqrtPriceUpper, first);
            afterFirst = toBalanceDelta(int128(residual) + firstPerps.toInt128(), firstUsd.toInt128());
        }

        uint256 splitFee = _markLiqFee(
            markPrice, toBalanceDelta(int128(residual), 0), sqrtPriceLower, sqrtPriceUpper, liquidity, first
        );
        splitFee += _markLiqFee(markPrice, afterFirst, sqrtPriceLower, sqrtPriceUpper, liquidity - first, total - first);

        uint256 oneShotFee = _markLiqFee(
            markPrice, toBalanceDelta(int128(residual), 0), sqrtPriceLower, sqrtPriceUpper, liquidity, total
        );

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
        view
    {
        (uint160 sqrtL, uint160 sqrtU) = _fuzzRange(lowerSeed, widthSeed);
        amt0 = int128(bound(int256(amt0), -1e24, 1e24));
        amt1 = int128(bound(int256(amt1), -1e24, 1e24));
        liquidity = uint128(bound(uint256(liquidity), 1, 1e18));
        markPrice = _fuzzMark(markPrice, sqrtL, sqrtU);
        uint160 from = _nearRange(fromSeed, sqrtL, sqrtU);
        uint160 to = _nearRange(toSeed, sqrtL, sqrtU);

        _assertPoolMoveWithinPnl(toBalanceDelta(amt0, amt1), from, to, sqrtL, sqrtU, liquidity, markPrice);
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
        view
    {
        (uint160 sqrtL, uint160 sqrtU) = _fuzzRange(lowerSeed, widthSeed);
        perpDebt = uint128(bound(uint256(perpDebt), 0, 1e24));
        int128 amt0 = -int128(perpDebt);
        amt1 = int128(bound(int256(amt1), -1e24, 1e24));
        liquidity = uint128(bound(uint256(liquidity), 1, 1e18));
        added = uint128(bound(uint256(added), 1, 1e18));
        markPrice = _fuzzMark(markPrice, sqrtL, sqrtU);
        uint160 sqrtAmm = _nearRange(ammSeed, sqrtL, sqrtU);

        _assertAddRaisesValueByDeposit(amt0, amt1, sqrtAmm, sqrtL, sqrtU, liquidity, added, markPrice);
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
        view
    {
        (uint160 sqrtL, uint160 sqrtU) = _fuzzRange(lowerSeed, widthSeed);
        amt0 = int128(bound(int256(amt0), -1e24, 1e24));
        amt1 = int128(bound(int256(amt1), -1e24, 1e24));
        liquidity = uint128(bound(uint256(liquidity), 1, 1e18));
        markPrice = _fuzzMark(markPrice, sqrtL, sqrtU);
        uint160 sqrtAmm = _nearRange(ammSeed, sqrtL, sqrtU);

        (uint256 value,) = perp.valPnl(toBalanceDelta(amt0, amt1), sqrtAmm, sqrtL, sqrtU, liquidity, markPrice);
        (uint256 perps, uint256 usd) = LiqAmts.getAmountsForLiquidity(sqrtAmm, sqrtL, sqrtU, liquidity);
        uint256 inventory = perps.fullMulDiv(markPrice, Q96) + usd;

        _assertWithinBalanceSheet(amt0, amt1, markPrice, value, inventory);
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

    /// @dev The liquidation fee on removing `removed` of a maker's `liquidity`, valued at `markPrice`.
    function _markLiqFee(
        uint256 markPrice,
        BalanceDelta delta,
        uint160 sqrtPriceLower,
        uint160 sqrtPriceUpper,
        uint128 liquidity,
        uint128 removed
    )
        internal
        view
        returns (uint256)
    {
        uint256 feeBase = perp.makerMarkLiqFeeBase(delta, sqrtPriceLower, sqrtPriceUpper, liquidity, removed, markPrice);
        return feeBase.fullMulDiv(LIQ_FEE, E6);
    }

    /// @dev Checks that moving the pool from `from` to `to` raises the maker's value by at most its PnL.
    function _assertPoolMoveWithinPnl(
        BalanceDelta delta,
        uint160 from,
        uint160 to,
        uint160 sqrtL,
        uint160 sqrtU,
        uint128 liquidity,
        uint256 markPrice
    )
        internal
        view
    {
        (uint256 valFrom, int256 pnlFrom) = perp.valPnl(delta, from, sqrtL, sqrtU, liquidity, markPrice);
        (uint256 valTo, int256 pnlTo) = perp.valPnl(delta, to, sqrtL, sqrtU, liquidity, markPrice);
        uint256 pnlGain = pnlTo > pnlFrom ? uint256(pnlTo - pnlFrom) : 0;
        assertLe(valTo, valFrom + pnlGain, "a pool move raised maker value beyond its pnl");
    }

    /// @dev Values a maker before and after it adds `added` liquidity at `sqrtAmm`, depositing the range's amounts.
    function _assertAddRaisesValueByDeposit(
        int128 amt0,
        int128 amt1,
        uint160 sqrtAmm,
        uint160 sqrtL,
        uint160 sqrtU,
        uint128 liquidity,
        uint128 added,
        uint256 markPrice
    )
        internal
        view
    {
        (uint256 valBefore,) = perp.valPnl(toBalanceDelta(amt0, amt1), sqrtAmm, sqrtL, sqrtU, liquidity, markPrice);
        (uint256 perps, uint256 usd) = LiqAmts.getAmountsForLiquidity(sqrtAmm, sqrtL, sqrtU, added);
        BalanceDelta addedDelta = toBalanceDelta(amt0 - perps.toInt128(), amt1 - usd.toInt128());
        (uint256 valAfter,) = perp.valPnl(addedDelta, sqrtAmm, sqrtL, sqrtU, liquidity + added, markPrice);
        assertGe(valAfter, valBefore + perps.fullMulDiv(markPrice, Q96), "the add did not raise value by its deposit");
    }

    /// @dev Checks a maker's `value` against its range `inventory` and position assets and debts at `markPrice`.
    function _assertWithinBalanceSheet(
        int128 amt0,
        int128 amt1,
        uint256 markPrice,
        uint256 value,
        uint256 inventory
    )
        internal
        pure
    {
        uint256 perpLeg = uint256(amt0 < 0 ? -int256(amt0) : int256(amt0)).fullMulDiv(markPrice, Q96);
        uint256 usdLeg = uint256(amt1 < 0 ? -int256(amt1) : int256(amt1));
        uint256 assets = inventory + (amt0 > 0 ? perpLeg : 0) + (amt1 > 0 ? usdLeg : 0);
        uint256 liabilities = (amt0 < 0 ? perpLeg : 0) + (amt1 < 0 ? usdLeg : 0);

        assertGe(value, inventory, "value below the range inventory");
        if (amt0 < 0) assertGe(value, perpLeg, "value below the perp debt");
        assertLe(value, assets.max(liabilities), "value above the balance sheet");
    }
}
