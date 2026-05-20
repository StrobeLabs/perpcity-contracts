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
}
