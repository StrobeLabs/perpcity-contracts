// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { Test } from "forge-std/Test.sol";
import { SignedFixedPointMathLib } from "src/libraries/SignedFixedPointMathLib.sol";

contract SignedFixedPointMathLibTest is Test {
    using SignedFixedPointMathLib for int256;

    // Happy paths

    function test_sFullMulDiv_RoundUpNegativeFractionReturnsZero() public pure {
        assertEq(int256(-1).sFullMulDiv(1, 2, true), 0);
    }

    function test_sFullMulDiv_RoundUpNegativeNonExact() public pure {
        assertEq(int256(-3).sFullMulDiv(1, 2, true), -1);
    }

    function test_sFullMulDiv_RoundUpPositiveNonExact() public pure {
        assertEq(int256(3).sFullMulDiv(1, 2, true), 2);
    }

    function test_fullMulGt_NoOverflow() public pure {
        assertTrue(SignedFixedPointMathLib.fullMulGt(3, 4, 2, 5));
        assertFalse(SignedFixedPointMathLib.fullMulGt(2, 5, 3, 4));
        assertFalse(SignedFixedPointMathLib.fullMulGt(6, 7, 14, 3));
    }

    function test_fullMulGt_OneOverflow() public pure {
        uint256 two128 = 1 << 128;
        assertTrue(SignedFixedPointMathLib.fullMulGt(two128, two128, type(uint256).max, 1));
        assertFalse(SignedFixedPointMathLib.fullMulGt(type(uint256).max, 1, two128, two128));
    }

    function test_fullMulGt_BothOverflow() public pure {
        uint256 two192 = 1 << 192;
        uint256 two80 = 1 << 80;
        uint256 two79 = 1 << 79;
        assertTrue(SignedFixedPointMathLib.fullMulGt(two192, two80, two192, two79));
        assertFalse(SignedFixedPointMathLib.fullMulGt(two192, two79, two192, two80));
    }

    function test_fullMulGt_Equals() public pure {
        assertFalse(
            SignedFixedPointMathLib.fullMulGt(
                type(uint256).max, type(uint256).max, type(uint256).max, type(uint256).max
            )
        );
    }

    function test_fullMulGt_Zeros() public pure {
        assertFalse(SignedFixedPointMathLib.fullMulGt(0, 5, 0, 9));
        assertFalse(SignedFixedPointMathLib.fullMulGt(1, 0, 0, 1));
        assertTrue(SignedFixedPointMathLib.fullMulGt(2, 3, 0, 0));
        assertFalse(SignedFixedPointMathLib.fullMulGt(0, 0, 2, 3));
    }

    function test_sFullMulDiv_SignedLimitsAndZeroProducts() public pure {
        int256 max = type(int256).max;
        assertEq(max.sFullMulDiv(1, 1, true), max);
        assertEq((-max).sFullMulDiv(1, 1, true), -max);
        assertEq(int256(type(int256).min).sFullMulDiv(1, 2, false), -(int256(1) << 254));
        assertEq(int256(0).sFullMulDiv(type(int256).min, 1, true), 0);
        assertEq(int256(type(int256).min).sFullMulDiv(0, 1, true), 0);
        assertEq(int256(-3).sFullMulDiv(-1, 2, false), 1);
        assertEq(int256(-3).sFullMulDiv(-1, 2, true), 2);
        assertEq(int256(3).sFullMulDiv(-1, 2, false), -1);
        assertEq(int256(3).sFullMulDiv(-1, 2, true), -1);
    }
}
