// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {PerpLogicHarness} from "./PerpLogicHarness.sol";
import {
    Capacity,
    Cumulatives,
    Maker,
    MakerFunding,
    PerpStorage,
    Position,
    Taker,
    TickInfo
} from "src/libraries/Structs.sol";
import {PerpLogic} from "src/libraries/PerpLogic.sol";
import {SignedFixedPointMathLib} from "src/libraries/SignedFixedPointMathLib.sol";
import {
    INT_Q96,
    Q96,
    Q192,
    E6,
    MIN_TICK,
    MAX_TICK,
    MIN_INDEX_X96,
    MAX_INDEX_X96,
    TICK_SPACING
} from "src/libraries/Constants.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {toBalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {LiquidityAmounts as LiqAmts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";

contract PerpLogicFundingMathFuzzTest is Test {
    using SignedFixedPointMathLib for int256;

    PerpStorage internal s;

    function test_makerFundingAccrued_BelowRangeScalesWithLiquidity() public pure {
        uint128 liquidity = 1e18;
        uint160 sqrtPriceLower = TickMath.getSqrtPriceAtTick(0);
        uint160 sqrtPriceUpper = TickMath.getSqrtPriceAtTick(60);
        Cumulatives memory cumls;
        Position memory pos;
        Maker memory maker;
        maker.liquidity = liquidity;
        MakerFunding memory makerFunding;
        makerFunding.belowX96 = int256(Q96);

        int256 inventoryBelowX96 =
            int256(uint256(liquidity)) * (int256(Q192 / sqrtPriceLower) - int256(Q192 / sqrtPriceUpper));
        int256 expected = inventoryBelowX96.sFullMulDiv(int256(Q96), Q192, true);

        assertEq(
            PerpLogic.makerFundingAccrued(cumls, pos, maker, makerFunding, sqrtPriceLower, sqrtPriceUpper),
            expected,
            "below-range funding must scale with liquidity"
        );
    }

    function test_makerCumlFunding_ReconstructsBelowAndAtUpper() public {
        int24 lowerTick = 0;
        int24 upperTick = 60;
        int256 q96 = int256(Q96);
        int256 q192 = int256(Q192);
        Cumulatives memory cumls;
        cumls.fundingX96 = 11 * q96;
        cumls.fundingDivSqrtPX192 = 17 * q192;
        s.ticks[lowerTick] = TickInfo(2 * q96, 3 * q192, 0);
        s.ticks[upperTick] = TickInfo(5 * q96, 7 * q192, 0);

        _assertMakerFunding(
            PerpLogic.makerCumlFunding(s, cumls, lowerTick, upperTick, lowerTick - 1),
            MakerFunding(9 * q96, -3 * q96, -4 * q192),
            "below range"
        );
        _assertMakerFunding(
            PerpLogic.makerCumlFunding(s, cumls, lowerTick, upperTick, upperTick),
            MakerFunding(2 * q96, 3 * q96, 4 * q192),
            "at upper boundary"
        );
    }

    /// forge-config: default.fuzz.runs = 256
    /// forge-config: ci.fuzz.runs = 100000
    function testFuzz_takerFundingMatchesQ96BaseLedger(int128 perpBalance, int256 cumlFundingDeltaX96) public pure {
        cumlFundingDeltaX96 = bound(cumlFundingDeltaX96, -(int256(1) << 140), int256(1) << 140);
        int256 fundingBaseX96 = int256(perpBalance) * INT_Q96;

        assertEq(
            _takerFunding(perpBalance, cumlFundingDeltaX96), fundingBaseX96.sFullMulDiv(cumlFundingDeltaX96, Q192, true)
        );
    }

    function _assertMakerFunding(MakerFunding memory actual, MakerFunding memory expected, string memory context)
        internal
        pure
    {
        assertEq(actual.belowX96, expected.belowX96, string.concat(context, ": below"));
        assertEq(actual.withinX96, expected.withinX96, string.concat(context, ": within"));
        assertEq(
            actual.divSqrtPriceWithinX192,
            expected.divSqrtPriceWithinX192,
            string.concat(context, ": div sqrt price within")
        );
    }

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

contract PerpLogicMathFuzzTest is Test {
    using FixedPointMathLib for uint256;

    PerpLogicHarness internal h;

    function setUp() public {
        h = new PerpLogicHarness();
    }

    function testFuzz_isHealthy_zeroPosValUsesOneDenominatorForPositiveEquity(uint256 equity, uint24 refMr)
        public
        view
    {
        equity = bound(equity, 1, uint256(uint128(type(int128).max)));
        bool healthy = h.isHealthy(int256(equity), 0, refMr);
        bool expected = equity * E6 >= refMr;
        assertEq(healthy, expected, "zero posVal should use denominator 1");
    }

    function testFuzz_isHealthy_zeroPosValAndZeroEquity_returnsTrueOnlyAtRefZero(uint24 refMr) public view {
        bool healthy = h.isHealthy(int256(0), 0, refMr);
        if (refMr == 0) assertTrue(healthy, "zero refMr is satisfied by anything");
        else assertFalse(healthy, "non-zero refMr cannot be satisfied with zero equity");
    }

    uint256 internal constant MAX_INT128 = uint256(uint128(type(int128).max));
    uint256 internal constant MAX_UINT128 = type(uint128).max;

    function testFuzz_isHealthy_negativeEquityNeverHealthy(uint256 negEq, uint256 posVal, uint24 refMr) public view {
        negEq = bound(negEq, 1, MAX_INT128);
        posVal = bound(posVal, 1, MAX_UINT128);
        refMr = uint24(bound(uint256(refMr), 1, type(uint24).max));
        bool healthy = h.isHealthy(-int256(negEq), posVal, refMr);
        assertFalse(healthy, "negative equity must never be healthy when refMr > 0");
    }

    function testFuzz_isHealthy_zeroEquityHealthyOnlyAtRefZero(uint256 posVal, uint24 refMr) public view {
        posVal = bound(posVal, 1, MAX_UINT128);
        bool healthy = h.isHealthy(int256(0), posVal, refMr);
        if (refMr == 0) assertTrue(healthy, "zero refMr means anything is healthy");
        else assertFalse(healthy, "zero equity cannot satisfy positive refMr");
    }

    function testFuzz_isHealthy_monotoneInEquity(uint256 eqLow, uint256 eqBump, uint256 posVal, uint24 refMr)
        public
        view
    {
        eqLow = bound(eqLow, 0, MAX_INT128 / 2);
        eqBump = bound(eqBump, 0, MAX_INT128 / 2);
        posVal = bound(posVal, 1, MAX_UINT128);

        bool lo = h.isHealthy(int256(eqLow), posVal, refMr);
        bool hi = h.isHealthy(int256(eqLow + eqBump), posVal, refMr);

        if (lo) assertTrue(hi, "isHealthy must be monotone-increasing in equity");
    }

    function testFuzz_isHealthy_monotoneInPosVal(uint256 equity, uint256 posValLow, uint256 posValBump, uint24 refMr)
        public
        view
    {
        equity = bound(equity, 0, MAX_INT128);
        posValLow = bound(posValLow, 1, MAX_UINT128 / 2);
        posValBump = bound(posValBump, 0, MAX_UINT128 / 2);

        uint256 posValHigh = posValLow + posValBump;
        bool lo = h.isHealthy(int256(equity), posValLow, refMr);
        bool hi = h.isHealthy(int256(equity), posValHigh, refMr);

        if (hi) assertTrue(lo, "isHealthy must be monotone-decreasing in posVal");
    }

    function testFuzz_valPnlSimple_posValIsAbsPerpValue(int128 amt0, int128 amt1, uint256 markP) public view {
        markP = bound(markP, 0, MAX_UINT128);
        (uint256 posVal,) = h.valPnlSimple(amt0, amt1, markP);
        uint256 absA0 = uint256(amt0 < 0 ? -int256(amt0) : int256(amt0));
        uint256 expected = (absA0 * markP) / Q96;
        assertEq(posVal, expected, "posVal must equal |amt0| * markP / Q96");
    }

    function testFuzz_valPnlSimple_zeroDeltaProducesZero(uint256 markP) public view {
        markP = bound(markP, 0, MAX_UINT128);
        (uint256 posVal, int256 pnl) = h.valPnlSimple(0, 0, markP);
        assertEq(posVal, 0, "posVal of zero delta must be zero");
        assertEq(pnl, int256(0), "pnl of zero delta must be zero");
    }

    function testFuzz_calcCapacity_zeroLiquidityProducesZero(uint160 sqrtAmm) public view {
        uint160 sqrtL = TickMath.getSqrtPriceAtTick(0);
        uint160 sqrtU = TickMath.getSqrtPriceAtTick(60);
        sqrtAmm = uint160(
            bound(
                uint256(sqrtAmm),
                uint256(TickMath.getSqrtPriceAtTick(MIN_TICK)),
                uint256(TickMath.getSqrtPriceAtTick(MAX_TICK))
            )
        );
        Capacity memory cap = h.calcCapacity(sqrtAmm, sqrtL, sqrtU, 0);
        assertEq(cap.long, 0);
        assertEq(cap.short, 0);
    }

    function testFuzz_calcCapacity_aboveRangeNoLong(uint128 liquidity) public view {
        liquidity = uint128(bound(uint256(liquidity), 1e9, 1e18));
        int24 tickLower = 100;
        int24 tickUpper = 200;
        uint160 sqrtL = TickMath.getSqrtPriceAtTick(tickLower);
        uint160 sqrtU = TickMath.getSqrtPriceAtTick(tickUpper);
        uint160 sqrtAmm = TickMath.getSqrtPriceAtTick(tickUpper + 1);
        Capacity memory cap = h.calcCapacity(sqrtAmm, sqrtL, sqrtU, liquidity);
        assertEq(cap.long, 0, "long capacity must be zero when price is above range");
        assertGt(cap.short, 0, "short capacity must stay positive when price is above range");
    }

    function testFuzz_calcCapacity_belowRangeNoShort(uint128 liquidity) public view {
        liquidity = uint128(bound(uint256(liquidity), 1e9, 1e18));
        int24 tickLower = 100;
        int24 tickUpper = 200;
        uint160 sqrtL = TickMath.getSqrtPriceAtTick(tickLower);
        uint160 sqrtU = TickMath.getSqrtPriceAtTick(tickUpper);
        uint160 sqrtAmm = TickMath.getSqrtPriceAtTick(tickLower - 1);
        Capacity memory cap = h.calcCapacity(sqrtAmm, sqrtL, sqrtU, liquidity);
        assertEq(cap.short, 0, "short capacity must be zero when price is below range");
        assertGt(cap.long, 0, "long capacity must stay positive when price is below range");
    }

    function testFuzz_calcCapacity_inRangeNeitherDominates(uint128 liquidity) public view {
        liquidity = uint128(bound(uint256(liquidity), 1e9, 1e18));
        int24 tickLower = 100;
        int24 tickUpper = 200;
        uint160 sqrtL = TickMath.getSqrtPriceAtTick(tickLower);
        uint160 sqrtU = TickMath.getSqrtPriceAtTick(tickUpper);
        uint160 sqrtAmm = TickMath.getSqrtPriceAtTick(150);
        Capacity memory cap = h.calcCapacity(sqrtAmm, sqrtL, sqrtU, liquidity);
        assertGt(cap.long, 0, "in-range should produce positive long capacity");
        assertGt(cap.short, 0, "in-range should produce positive short capacity");
    }

    /// @dev Splitting a removal at fixed prices cannot increase its fee beyond per-call fee flooring.
    /// forge-config: default.fuzz.runs = 256
    /// forge-config: ci.fuzz.runs = 30000
    function testFuzz_makerSplitFeeDoesNotExceedOneShot(
        uint256 markRaw,
        uint8 widthRaw,
        uint128 liquidityRaw,
        uint128 totalRaw,
        uint128 firstRaw,
        uint128 residualRaw
    ) public view {
        uint256 markPrice = bound(markRaw, MIN_INDEX_X96, MAX_INDEX_X96);
        int24 halfWidth = int24(uint24(bound(uint256(widthRaw), 1, 128))) * TICK_SPACING;
        uint128 liquidity = uint128(bound(uint256(liquidityRaw), 2, 1_000_000_000_000));
        uint128 total = uint128(bound(uint256(totalRaw), 2, liquidity));
        uint128 first = uint128(bound(uint256(firstRaw), 1, total - 1));
        int128 residual = int128(uint128(bound(uint256(residualRaw), 1, 1_000_000_000_000)));

        uint160 sqrtAmmPrice = TickMath.getSqrtPriceAtTick(39120);
        uint160 sqrtPriceLower = TickMath.getSqrtPriceAtTick(39120 - halfWidth);
        uint160 sqrtPriceUpper = TickMath.getSqrtPriceAtTick(39120 + halfWidth);
        (uint256 valBefore, int256 pnlBefore) =
            h.makerValPnl(residual, 0, sqrtAmmPrice, sqrtPriceLower, sqrtPriceUpper, liquidity, markPrice);

        (uint256 firstPerps, uint256 firstUsd) =
            LiqAmts.getAmountsForLiquidity(sqrtAmmPrice, sqrtPriceLower, sqrtPriceUpper, first);
        (uint256 valMid, int256 pnlMid) = h.makerValPnl(
            residual + int128(uint128(firstPerps)),
            int128(uint128(firstUsd)),
            sqrtAmmPrice,
            sqrtPriceLower,
            sqrtPriceUpper,
            liquidity - first,
            markPrice
        );

        uint128 second = total - first;
        (uint256 secondPerps, uint256 secondUsd) =
            LiqAmts.getAmountsForLiquidity(sqrtAmmPrice, sqrtPriceLower, sqrtPriceUpper, second);
        (uint256 valAfterSplit, int256 pnlAfterSplit) = h.makerValPnl(
            residual + int128(uint128(firstPerps + secondPerps)),
            int128(uint128(firstUsd + secondUsd)),
            sqrtAmmPrice,
            sqrtPriceLower,
            sqrtPriceUpper,
            liquidity - total,
            markPrice
        );

        uint256 splitFee = h.makerLiqFeeBase(valBefore, pnlBefore, valMid, pnlMid).fullMulDiv(0.01e6, E6);
        splitFee += h.makerLiqFeeBase(valMid, pnlMid, valAfterSplit, pnlAfterSplit).fullMulDiv(0.01e6, E6);

        (uint256 totalPerps, uint256 totalUsd) =
            LiqAmts.getAmountsForLiquidity(sqrtAmmPrice, sqrtPriceLower, sqrtPriceUpper, total);
        (uint256 valAfterOneShot, int256 pnlAfterOneShot) = h.makerValPnl(
            residual + int128(uint128(totalPerps)),
            int128(uint128(totalUsd)),
            sqrtAmmPrice,
            sqrtPriceLower,
            sqrtPriceUpper,
            liquidity - total,
            markPrice
        );
        uint256 oneShotFee =
            h.makerLiqFeeBase(valBefore, pnlBefore, valAfterOneShot, pnlAfterOneShot).fullMulDiv(0.01e6, E6);

        assertLe(splitFee, oneShotFee + 2, "split fee exceeds one-shot fee");
    }

    /// @dev At a fixed mark a pool move raises a maker's value by at most what it raises its PnL. PnL is lowest with
    /// the pool at the mark, so no trade can push health below its at-mark level while that level is at most 100%.
    /// Valuing only the uncovered short broke this: a buy through the range raised it at first order, PnL at second.
    function testFuzz_makerValPnl_PoolMoveRaisesValueNoMoreThanPnl(
        int128 amt0Raw,
        int128 amt1Raw,
        uint16 lowerRaw,
        uint16 widthRaw,
        uint128 liquidityRaw,
        uint256 markRaw,
        uint256 fromRaw,
        uint256 toRaw
    ) public view {
        (uint160 sqrtL, uint160 sqrtU) = _fuzzRange(lowerRaw, widthRaw);
        int128 amt0 = int128(bound(int256(amt0Raw), -1e24, 1e24));
        int128 amt1 = int128(bound(int256(amt1Raw), -1e24, 1e24));
        uint128 liquidity = uint128(bound(uint256(liquidityRaw), 1, 1e18));
        uint256 markPrice = _fuzzMark(markRaw, sqrtL, sqrtU);
        uint160 from = _nearRange(fromRaw, sqrtL, sqrtU);
        uint160 to = _nearRange(toRaw, sqrtL, sqrtU);

        (uint256 valFrom, int256 pnlFrom) = h.makerValPnl(amt0, amt1, from, sqrtL, sqrtU, liquidity, markPrice);
        (uint256 valTo, int256 pnlTo) = h.makerValPnl(amt0, amt1, to, sqrtL, sqrtU, liquidity, markPrice);
        uint256 pnlGain = pnlTo > pnlFrom ? uint256(pnlTo - pnlFrom) : 0;
        assertLe(valTo, valFrom + pnlGain, "a pool move raised maker value beyond its pnl");
    }

    /// @dev Liquidity a short maker adds deposits perps it then owes, so its value rises by at least their notional at
    /// mark: an add against earlier sales can never ride on the existing requirement.
    function testFuzz_makerValPnl_ShortMakerAddRaisesValueByDepositedPerps(
        uint128 debtRaw,
        int128 amt1Raw,
        uint16 lowerRaw,
        uint16 widthRaw,
        uint128 liquidityRaw,
        uint128 addedRaw,
        uint256 markRaw,
        uint256 ammRaw
    ) public view {
        (uint160 sqrtL, uint160 sqrtU) = _fuzzRange(lowerRaw, widthRaw);
        int128 amt0 = -int128(uint128(bound(uint256(debtRaw), 0, 1e24)));
        int128 amt1 = int128(bound(int256(amt1Raw), -1e24, 1e24));
        uint128 liquidity = uint128(bound(uint256(liquidityRaw), 1, 1e18));
        uint128 added = uint128(bound(uint256(addedRaw), 1, 1e18));
        uint256 markPrice = _fuzzMark(markRaw, sqrtL, sqrtU);
        uint160 sqrtAmm = _nearRange(ammRaw, sqrtL, sqrtU);

        (uint256 valBefore,) = h.makerValPnl(amt0, amt1, sqrtAmm, sqrtL, sqrtU, liquidity, markPrice);
        (uint256 perps, uint256 usd) = LiqAmts.getAmountsForLiquidity(sqrtAmm, sqrtL, sqrtU, added);
        (uint256 valAfter,) = h.makerValPnl(
            amt0 - int128(uint128(perps)),
            amt1 - int128(uint128(usd)),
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
        int128 amt0Raw,
        int128 amt1Raw,
        uint16 lowerRaw,
        uint16 widthRaw,
        uint128 liquidityRaw,
        uint256 markRaw,
        uint256 ammRaw
    ) public view {
        (uint160 sqrtL, uint160 sqrtU) = _fuzzRange(lowerRaw, widthRaw);
        int128 amt0 = int128(bound(int256(amt0Raw), -1e24, 1e24));
        int128 amt1 = int128(bound(int256(amt1Raw), -1e24, 1e24));
        uint128 liquidity = uint128(bound(uint256(liquidityRaw), 1, 1e18));
        uint256 markPrice = _fuzzMark(markRaw, sqrtL, sqrtU);
        uint160 sqrtAmm = _nearRange(ammRaw, sqrtL, sqrtU);

        (uint256 value,) = h.makerValPnl(amt0, amt1, sqrtAmm, sqrtL, sqrtU, liquidity, markPrice);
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

    function _fuzzRange(uint16 lowerRaw, uint16 widthRaw) internal pure returns (uint160 sqrtL, uint160 sqrtU) {
        int24 lower = int24(int256(bound(uint256(lowerRaw), 0, 2000))) * TICK_SPACING - 30000;
        int24 upper = lower + int24(int256(bound(uint256(widthRaw), 1, 1000))) * TICK_SPACING;
        (sqrtL, sqrtU) = (TickMath.getSqrtPriceAtTick(lower), TickMath.getSqrtPriceAtTick(upper));
    }

    /// @dev A sqrt price from half the range's lower bound to twice its upper bound: below, inside, or above it.
    function _nearRange(uint256 raw, uint160 sqrtL, uint160 sqrtU) internal pure returns (uint160) {
        return uint160(bound(raw, sqrtL / 2, uint256(sqrtU) * 2));
    }

    function _fuzzMark(uint256 raw, uint160 sqrtL, uint160 sqrtU) internal pure returns (uint256) {
        uint256 sqrtMark = _nearRange(raw, sqrtL, sqrtU);
        return sqrtMark.fullMulDiv(sqrtMark, Q96);
    }
}
