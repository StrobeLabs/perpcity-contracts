// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {SignedFixedPointMathLib} from "src/libraries/SignedFixedPointMathLib.sol";

import {stdError} from "forge-std/StdError.sol";
import {FixedPointMathLib} from "solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "solady/src/utils/SafeCastLib.sol";

contract SignedFixedPointMathLibTest is Test {
    using SignedFixedPointMathLib for int256;

    function test_sFullMulDiv_roundUpNegativeFractionReturnsZero() public pure {
        assertEq(int256(-1).sFullMulDiv(1, 2, true), 0);
    }

    function test_sFullMulDiv_roundUpNegativeNonExact() public pure {
        assertEq(int256(-3).sFullMulDiv(1, 2, true), -1);
    }

    function test_sFullMulDiv_roundUpPositiveNonExact() public pure {
        assertEq(int256(3).sFullMulDiv(1, 2, true), 2);
    }

    function test_fullMulGt_noOverflow() public pure {
        assertTrue(SignedFixedPointMathLib.fullMulGt(3, 4, 2, 5));
        assertFalse(SignedFixedPointMathLib.fullMulGt(2, 5, 3, 4));
        assertFalse(SignedFixedPointMathLib.fullMulGt(6, 7, 14, 3));
    }

    function test_fullMulGt_oneOverflow() public pure {
        uint256 two128 = 1 << 128;
        assertTrue(SignedFixedPointMathLib.fullMulGt(two128, two128, type(uint256).max, 1));
        assertFalse(SignedFixedPointMathLib.fullMulGt(type(uint256).max, 1, two128, two128));
    }

    function test_fullMulGt_bothOverflow() public pure {
        uint256 two192 = 1 << 192;
        uint256 two80 = 1 << 80;
        uint256 two79 = 1 << 79;
        assertTrue(SignedFixedPointMathLib.fullMulGt(two192, two80, two192, two79));
        assertFalse(SignedFixedPointMathLib.fullMulGt(two192, two79, two192, two80));
    }

    function test_fullMulGt_equals() public pure {
        assertFalse(
            SignedFixedPointMathLib.fullMulGt(
                type(uint256).max, type(uint256).max, type(uint256).max, type(uint256).max
            )
        );
    }

    function test_fullMulGt_zeros() public pure {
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

    function test_sFullMulDiv_Reverts_ZeroDenominator() public {
        vm.expectRevert(FixedPointMathLib.FullMulDivFailed.selector);
        this.mulDiv(1, 1, 0, false);
        vm.expectRevert(FixedPointMathLib.FullMulDivFailed.selector);
        this.mulDiv(0, 1, 0, true);
    }

    function test_sFullMulDiv_Reverts_UnsignedQuotientOverflow() public {
        vm.expectRevert(FixedPointMathLib.FullMulDivFailed.selector);
        this.mulDiv(type(int256).min, type(int256).min, 1, false);
    }

    function test_sFullMulDiv_Reverts_AbsoluteResultAboveSignedMax() public {
        vm.expectRevert(SafeCastLib.Overflow.selector);
        this.mulDiv(type(int256).max, 2, 1, false);
        vm.expectRevert(SafeCastLib.Overflow.selector);
        this.mulDiv(type(int256).min, 1, 1, false);
    }

    function test_sFullMulDiv_Reverts_RoundingAboveSignedMax() public {
        int256 max = type(int256).max;
        // (max - 1)^2 / (max - 2) has quotient max and remainder one.
        assertEq((max - 1).sFullMulDiv(max - 1, uint256(max - 2), false), max);
        vm.expectRevert(stdError.arithmeticError);
        this.mulDiv(max - 1, max - 1, uint256(max - 2), true);
    }

    /// @dev External call boundary for expectRevert; success cases call the library directly.
    function mulDiv(int256 a, int256 b, uint256 denominator, bool roundUp) external pure returns (int256) {
        return SignedFixedPointMathLib.sFullMulDiv(a, b, denominator, roundUp);
    }
}
