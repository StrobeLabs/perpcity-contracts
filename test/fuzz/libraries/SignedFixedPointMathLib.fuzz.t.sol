// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {SignedFixedPointMathLib} from "../../../src/libraries/SignedFixedPointMathLib.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";

contract SignedFixedPointMathLibHarness {
    function sFullMulDiv(int256 a, int256 b, uint256 d, bool roundUp) external pure returns (int256) {
        return SignedFixedPointMathLib.sFullMulDiv(a, b, d, roundUp);
    }
}

contract SignedFixedPointMathLibFuzzTest is Test {
    SignedFixedPointMathLibHarness internal h;

    int256 internal constant MAX_INPUT = int256(uint256(2 ** 120));
    int256 internal constant MIN_INPUT = -int256(uint256(2 ** 120));

    function setUp() public {
        h = new SignedFixedPointMathLibHarness();
    }

    function _bound(int256 x) internal pure returns (int256) {
        return bound(x, MIN_INPUT, MAX_INPUT);
    }

    function testFuzz_zeroOperandReturnsZero(int256 b, uint256 d, bool roundUp) public view {
        b = _bound(b);
        d = bound(d, 1, type(uint256).max);
        assertEq(h.sFullMulDiv(0, b, d, roundUp), int256(0), "0 * b should yield 0");
        assertEq(h.sFullMulDiv(b, 0, d, roundUp), int256(0), "b * 0 should yield 0");
    }

    function testFuzz_signCorrectness(int256 a, int256 b, uint256 d) public view {
        a = _bound(a);
        b = _bound(b);
        d = bound(d, 1, type(uint128).max);
        if (a == 0 || b == 0) return;

        int256 result = h.sFullMulDiv(a, b, d, false);
        if (result == 0) return;

        bool aPos = a > 0;
        bool bPos = b > 0;
        bool expectPositive = aPos == bPos;

        if (expectPositive) assertGt(result, int256(0), "expected positive result");
        else assertLt(result, int256(0), "expected negative result");
    }

    function testFuzz_matchesUnsignedFloor(uint256 a, uint256 b, uint256 d) public view {
        a = bound(a, 0, uint256(MAX_INPUT));
        b = bound(b, 0, uint256(MAX_INPUT));
        d = bound(d, 1, type(uint128).max);

        int256 signed = h.sFullMulDiv(int256(a), int256(b), d, false);
        uint256 unsignedExpected = FixedPointMathLib.fullMulDiv(a, b, d);
        assertEq(uint256(signed), unsignedExpected, "positive sFullMulDiv should match fullMulDiv");
    }

    function testFuzz_roundUpAtMostOneAboveFloor(int256 a, int256 b, uint256 d) public view {
        a = _bound(a);
        b = _bound(b);
        d = bound(d, 1, type(uint128).max);

        int256 floored = h.sFullMulDiv(a, b, d, false);
        int256 rounded = h.sFullMulDiv(a, b, d, true);

        int256 diff = rounded - floored;
        assertGe(diff, int256(0), "roundUp must not be less than floor");
        assertLe(diff, int256(1), "roundUp must be at most 1 greater than floor");
    }

    function testFuzz_zeroDenominatorReverts(int256 a, int256 b, bool roundUp) public {
        a = _bound(a);
        b = _bound(b);
        if (a == 0 || b == 0) return;
        vm.expectRevert();
        h.sFullMulDiv(a, b, 0, roundUp);
    }

    function testFuzz_negationSymmetry(int256 a, int256 b, uint256 d) public view {
        a = bound(a, -MAX_INPUT, MAX_INPUT);
        b = bound(b, -MAX_INPUT, MAX_INPUT);
        d = bound(d, 1, type(uint128).max);
        if (a == type(int256).min || b == type(int256).min) return;

        int256 r1 = h.sFullMulDiv(a, b, d, false);
        int256 r2 = h.sFullMulDiv(-a, b, d, false);

        assertEq(r1 + r2, int256(0), "(-a)*b should equal -(a*b)");
    }
}
