// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {SignedFixedPointMathLib} from "../../../src/libraries/SignedFixedPointMathLib.sol";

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

    /// rd3-I-20: type(int256).min * 1 / 1 is representable as type(int256).min, but its magnitude 2**255 is
    /// not a positive int256. The helper must return int256.min directly instead of reverting on the cast.
    function test_sFullMulDiv_int256MinIsRepresentable() public pure {
        assertEq(type(int256).min.sFullMulDiv(1, 1, false), type(int256).min);
        assertEq(int256(1).sFullMulDiv(type(int256).min, 1, false), type(int256).min);
        // A positive operand pair that divides down to 2**255 magnitude also resolves.
        assertEq(type(int256).min.sFullMulDiv(2, 2, false), type(int256).min);
    }
}
