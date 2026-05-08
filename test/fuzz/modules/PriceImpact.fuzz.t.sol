// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {PriceImpact} from "../../../src/modules/PriceImpact.sol";

contract PriceImpactFuzzTest is Test {
    PriceImpact internal pi;

    uint256 internal constant MAX_EMA = type(uint128).max;

    function setUp() public {
        pi = new PriceImpact();
    }

    function testFuzz_sqrtPriceBounds_minLeqMax(uint256 ammPrice, uint256 index, uint256 emaAmm, uint256 emaIndex)
        public
        view
    {
        emaAmm = bound(emaAmm, 0, MAX_EMA);

        (uint256 sqrtMin, uint256 sqrtMax) = pi.sqrtPriceBounds(ammPrice, index, emaAmm, emaIndex);

        assertLe(sqrtMin, sqrtMax, "sqrtMin must be <= sqrtMax");
    }

    function testFuzz_sqrtPriceBounds_zeroEmaProducesZero(uint256 ammPrice, uint256 index, uint256 emaIndex)
        public
        view
    {
        (uint256 sqrtMin, uint256 sqrtMax) = pi.sqrtPriceBounds(ammPrice, index, 0, emaIndex);
        assertEq(sqrtMin, 0, "sqrtMin should be 0 when emaAmm = 0");
        assertEq(sqrtMax, 0, "sqrtMax should be 0 when emaAmm = 0");
    }

    function testFuzz_sqrtPriceBounds_monotoneInEmaAmm(uint256 emaLow, uint256 emaBump) public view {
        emaLow = bound(emaLow, 0, MAX_EMA / 2);
        emaBump = bound(emaBump, 0, MAX_EMA / 2);
        uint256 emaHigh = emaLow + emaBump;

        (uint256 minLo, uint256 maxLo) = pi.sqrtPriceBounds(0, 0, emaLow, 0);
        (uint256 minHi, uint256 maxHi) = pi.sqrtPriceBounds(0, 0, emaHigh, 0);

        assertGe(minHi, minLo, "sqrtMin must be monotone in emaAmm");
        assertGe(maxHi, maxLo, "sqrtMax must be monotone in emaAmm");
    }

    function testFuzz_sqrtPriceBounds_independentOfOtherInputs(
        uint256 ammPriceA,
        uint256 ammPriceB,
        uint256 indexA,
        uint256 indexB,
        uint256 emaIndexA,
        uint256 emaIndexB,
        uint256 emaAmm
    ) public view {
        emaAmm = bound(emaAmm, 0, MAX_EMA);

        (uint256 minA, uint256 maxA) = pi.sqrtPriceBounds(ammPriceA, indexA, emaAmm, emaIndexA);
        (uint256 minB, uint256 maxB) = pi.sqrtPriceBounds(ammPriceB, indexB, emaAmm, emaIndexB);

        assertEq(minA, minB, "sqrtMin should depend only on emaAmm");
        assertEq(maxA, maxB, "sqrtMax should depend only on emaAmm");
    }
}
