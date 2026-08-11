// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {PriceImpact} from "../../mocks/PriceImpact.sol";

contract PriceImpactFuzzTest is Test {
    PriceImpact internal pi;

    uint256 internal constant DEVIATION = 0.1e18;
    uint256 internal constant MAX_INDEX = type(uint128).max;

    function setUp() public {
        pi = new PriceImpact(DEVIATION);
    }

    function testFuzz_sqrtPriceBounds_minLeqMax(uint256 ammPrice, uint256 index, uint256 emaAmm, uint256 emaIndex)
        public
        view
    {
        index = bound(index, 0, MAX_INDEX);

        (uint256 sqrtMin, uint256 sqrtMax) = pi.sqrtPriceBounds(ammPrice, index, emaAmm, emaIndex);

        assertLe(sqrtMin, sqrtMax, "sqrtMin must be <= sqrtMax");
    }

    function testFuzz_sqrtPriceBounds_zeroIndexProducesZero(uint256 ammPrice, uint256 emaAmm, uint256 emaIndex)
        public
        view
    {
        (uint256 sqrtMin, uint256 sqrtMax) = pi.sqrtPriceBounds(ammPrice, 0, emaAmm, emaIndex);
        assertEq(sqrtMin, 0, "sqrtMin should be 0 when index = 0");
        assertEq(sqrtMax, 0, "sqrtMax should be 0 when index = 0");
    }

    function testFuzz_sqrtPriceBounds_monotoneInIndex(uint256 indexLow, uint256 indexBump) public view {
        indexLow = bound(indexLow, 0, MAX_INDEX / 2);
        indexBump = bound(indexBump, 0, MAX_INDEX / 2);
        uint256 indexHigh = indexLow + indexBump;

        (uint256 minLo, uint256 maxLo) = pi.sqrtPriceBounds(0, indexLow, 0, 0);
        (uint256 minHi, uint256 maxHi) = pi.sqrtPriceBounds(0, indexHigh, 0, 0);

        assertGe(minHi, minLo, "sqrtMin must be monotone in index");
        assertGe(maxHi, maxLo, "sqrtMax must be monotone in index");
    }

    function testFuzz_sqrtPriceBounds_independentOfOtherInputs(
        uint256 ammPriceA,
        uint256 ammPriceB,
        uint256 emaAmmA,
        uint256 emaAmmB,
        uint256 emaIndexA,
        uint256 emaIndexB,
        uint256 index
    ) public view {
        index = bound(index, 0, MAX_INDEX);

        (uint256 minA, uint256 maxA) = pi.sqrtPriceBounds(ammPriceA, index, emaAmmA, emaIndexA);
        (uint256 minB, uint256 maxB) = pi.sqrtPriceBounds(ammPriceB, index, emaAmmB, emaIndexB);

        assertEq(minA, minB, "sqrtMin should depend only on index");
        assertEq(maxA, maxB, "sqrtMax should depend only on index");
    }
}
