// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {PerpLogicHarness} from "./PerpLogicHarness.sol";
import {Capacity} from "../../../src/libraries/Structs.sol";
import {Q96, MIN_TICK, MAX_TICK} from "../../../src/libraries/Constants.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";

contract PerpLogicMathFuzzTest is Test {
    PerpLogicHarness internal h;

    function setUp() public {
        h = new PerpLogicHarness();
    }

    /// @dev With positive equity and zero posVal, isHealthy delegates to fullMulDiv(E6, 0)
    /// which reverts via solady's FullMulDivFailed. Pin to that selector so an unrelated
    /// future revert doesn't make the test silently still pass.
    function testFuzz_isHealthy_revertsOnZeroPosValWithPositiveEquity(uint256 equity, uint24 refMr) public {
        equity = bound(equity, 1, uint256(uint128(type(int128).max)));
        vm.expectRevert(FixedPointMathLib.FullMulDivFailed.selector);
        h.isHealthy(int256(equity), 0, refMr);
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
        (uint256 posVal, int256 pnl) = h.valPnlSimple(amt0, amt1, markP);
        pnl;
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

    /// @dev A band wide enough (whole tick space) to never clip the maker range, isolating the side-of-price behavior.
    function _wideBand() internal pure returns (uint256 sqrtBandMin, uint256 sqrtBandMax) {
        sqrtBandMin = uint256(TickMath.getSqrtPriceAtTick(MIN_TICK));
        sqrtBandMax = uint256(TickMath.getSqrtPriceAtTick(MAX_TICK));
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
        (uint256 bMin, uint256 bMax) = _wideBand();
        Capacity memory cap = h.calcCapacity(sqrtAmm, sqrtL, sqrtU, 0, bMin, bMax);
        assertEq(cap.long, 0);
        assertEq(cap.short, 0);
    }

    /// Mechanism D: a maker range sitting BELOW the price (price above the range) backs the LONG side — a
    /// long-closing sell traverses down into it. It contributes no short capacity.
    function testFuzz_calcCapacity_rangeBelowPrice_backsLongOnly(uint128 liquidity) public view {
        liquidity = uint128(bound(uint256(liquidity), 1e9, 1e18));
        uint160 sqrtL = TickMath.getSqrtPriceAtTick(100);
        uint160 sqrtU = TickMath.getSqrtPriceAtTick(200);
        uint160 sqrtAmm = TickMath.getSqrtPriceAtTick(201); // price above the range
        (uint256 bMin, uint256 bMax) = _wideBand();
        Capacity memory cap = h.calcCapacity(sqrtAmm, sqrtL, sqrtU, liquidity, bMin, bMax);
        assertGt(cap.long, 0, "range below price backs long (close-executable) capacity");
        assertEq(cap.short, 0, "range below price backs no short capacity");
    }

    /// Mechanism D: a maker range sitting ABOVE the price (price below the range) backs the SHORT side — a
    /// short-closing buy traverses up into it. It contributes no long capacity.
    function testFuzz_calcCapacity_rangeAbovePrice_backsShortOnly(uint128 liquidity) public view {
        liquidity = uint128(bound(uint256(liquidity), 1e9, 1e18));
        uint160 sqrtL = TickMath.getSqrtPriceAtTick(100);
        uint160 sqrtU = TickMath.getSqrtPriceAtTick(200);
        uint160 sqrtAmm = TickMath.getSqrtPriceAtTick(99); // price below the range
        (uint256 bMin, uint256 bMax) = _wideBand();
        Capacity memory cap = h.calcCapacity(sqrtAmm, sqrtL, sqrtU, liquidity, bMin, bMax);
        assertGt(cap.short, 0, "range above price backs short (close-executable) capacity");
        assertEq(cap.long, 0, "range above price backs no long capacity");
    }

    function testFuzz_calcCapacity_inRangeWithinBand_bothSides(uint128 liquidity) public view {
        liquidity = uint128(bound(uint256(liquidity), 1e9, 1e18));
        uint160 sqrtL = TickMath.getSqrtPriceAtTick(100);
        uint160 sqrtU = TickMath.getSqrtPriceAtTick(200);
        uint160 sqrtAmm = TickMath.getSqrtPriceAtTick(150);
        (uint256 bMin, uint256 bMax) = _wideBand();
        Capacity memory cap = h.calcCapacity(sqrtAmm, sqrtL, sqrtU, liquidity, bMin, bMax);
        assertGt(cap.long, 0, "in-range within band produces positive long capacity");
        assertGt(cap.short, 0, "in-range within band produces positive short capacity");
    }

    /// Mechanism D: liquidity sitting entirely OUTSIDE the price-impact band is not reachable by a bounded
    /// closing swap and contributes ZERO capacity on both sides.
    function testFuzz_calcCapacity_outOfBandRange_yieldsZero(uint128 liquidity) public view {
        liquidity = uint128(bound(uint256(liquidity), 1e9, 1e18));
        // Range [tick 100, 200] sits entirely ABOVE a band whose ceiling is tick 60.
        uint160 sqrtL = TickMath.getSqrtPriceAtTick(100);
        uint160 sqrtU = TickMath.getSqrtPriceAtTick(200);
        uint160 sqrtAmm = TickMath.getSqrtPriceAtTick(50); // price inside the band, below the range
        uint256 bMin = uint256(TickMath.getSqrtPriceAtTick(40));
        uint256 bMax = uint256(TickMath.getSqrtPriceAtTick(60));
        Capacity memory cap = h.calcCapacity(sqrtAmm, sqrtL, sqrtU, liquidity, bMin, bMax);
        assertEq(cap.long, 0, "out-of-band range backs no long capacity");
        assertEq(cap.short, 0, "out-of-band range backs no short capacity");
    }
}
