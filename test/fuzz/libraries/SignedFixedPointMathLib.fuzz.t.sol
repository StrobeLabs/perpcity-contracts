// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {SignedFixedPointMathLib} from "../../../src/libraries/SignedFixedPointMathLib.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";

contract SignedFixedPointMathLibHarness {
    function sFullMulDiv(int256 a, int256 b, uint256 d, bool roundUp) external pure returns (int256) {
        return SignedFixedPointMathLib.sFullMulDiv(a, b, d, roundUp);
    }

    function fullMulGt(uint256 a, uint256 b, uint256 x, uint256 y) external pure returns (bool) {
        return SignedFixedPointMathLib.fullMulGt(a, b, x, y);
    }

    function fullMulGte(uint256 a, uint256 b, uint256 x, uint256 y) external pure returns (bool) {
        return SignedFixedPointMathLib.fullMulGte(a, b, x, y);
    }

    function healthRatioImproved(
        int256 equityAfter,
        uint256 valAfter,
        int256 equityBefore,
        uint256 valBefore,
        bool strict
    ) external pure returns (bool) {
        return SignedFixedPointMathLib.healthRatioImproved(equityAfter, valAfter, equityBefore, valBefore, strict);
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

    function _mul256x256(uint256 a, uint256 b)
        internal
        pure
        returns (uint256 lo0, uint256 lo1, uint256 hi0, uint256 hi1)
    {
        uint256 a0 = uint128(a);
        uint256 a1 = a >> 128;
        uint256 b0 = uint128(b);
        uint256 b1 = b >> 128;

        uint256 p00 = a0 * b0;
        uint256 p01 = a0 * b1;
        uint256 p10 = a1 * b0;
        uint256 p11 = a1 * b1;

        lo0 = uint128(p00);
        uint256 limb1 = (p00 >> 128) + uint128(p01) + uint128(p10);
        lo1 = uint128(limb1);
        uint256 limb2 = (p01 >> 128) + (p10 >> 128) + uint128(p11) + (limb1 >> 128);
        hi0 = uint128(limb2);
        hi1 = (p11 >> 128) + (limb2 >> 128);
    }

    function _cmpProducts(uint256 a, uint256 b, uint256 x, uint256 y) internal pure returns (int256) {
        (uint256 a0, uint256 a1, uint256 a2, uint256 a3) = _mul256x256(a, b);
        (uint256 x0, uint256 x1, uint256 x2, uint256 x3) = _mul256x256(x, y);
        if (a3 != x3) return a3 > x3 ? int256(1) : int256(-1);
        if (a2 != x2) return a2 > x2 ? int256(1) : int256(-1);
        if (a1 != x1) return a1 > x1 ? int256(1) : int256(-1);
        if (a0 != x0) return a0 > x0 ? int256(1) : int256(-1);
        return 0;
    }

    function testFuzz_fullMulGt_matchesOracle(uint256 a, uint256 b, uint256 x, uint256 y) public view {
        int256 cmp = _cmpProducts(a, b, x, y);
        assertEq(h.fullMulGt(a, b, x, y), cmp > 0, "fullMulGt");
        assertEq(h.fullMulGte(a, b, x, y), cmp >= 0, "fullMulGte");
    }

    function testFuzz_healthRatioImproved_matchesOracle(
        int256 equityAfter,
        uint256 valAfter,
        int256 equityBefore,
        uint256 valBefore,
        bool strict
    ) public view {
        bool improved;
        if (equityBefore < 0 && equityAfter >= 0) {
            improved = true;
        } else if (equityBefore >= 0 && equityAfter < 0) {
            improved = false;
        } else {
            uint256 afterDen = valAfter == 0 ? 1 : valAfter;
            uint256 beforeDen = valBefore == 0 ? 1 : valBefore;
            int256 cmp;
            if (equityAfter >= 0) {
                cmp = _cmpProducts(uint256(equityAfter), beforeDen, uint256(equityBefore), afterDen);
            } else {
                cmp = _cmpProducts(
                    FixedPointMathLib.abs(equityAfter), beforeDen, FixedPointMathLib.abs(equityBefore), afterDen
                );
                cmp = -cmp;
            }
            improved = strict ? cmp > 0 : cmp >= 0;
        }

        assertEq(h.healthRatioImproved(equityAfter, valAfter, equityBefore, valBefore, strict), improved);
    }
}
