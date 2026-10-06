// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {PerpLiquidationLogic} from "src/libraries/PerpLiquidationLogic.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";

contract HealthRatioHarness {
    function healthImproved(int256 equityBefore, uint256 valBefore, int256 equityAfter, uint256 valAfter)
        external
        pure
        returns (bool)
    {
        return PerpLiquidationLogic.healthImproved(equityBefore, valBefore, equityAfter, valAfter);
    }
}

contract HealthRatioTest is Test {
    HealthRatioHarness internal h;

    function setUp() public {
        h = new HealthRatioHarness();
    }

    function test_tinyPositiveImprovement() public view {
        assertTrue(h.healthImproved(1_500_000, 2e6, 1_500_001, 2e6));
    }

    function test_tinyPositiveWorsening() public view {
        assertFalse(h.healthImproved(1_500_001, 2e6, 1_500_000, 2e6));
    }

    function test_equalRatios() public view {
        assertFalse(h.healthImproved(20, 40, 10, 20));
    }

    function test_signRecovery() public view {
        assertTrue(h.healthImproved(-5, 50, 0, 100));
    }

    function test_signCollapse() public view {
        assertFalse(h.healthImproved(5, 50, -1, 100));
    }

    function test_bothNegativeLessUnderwater() public view {
        assertTrue(h.healthImproved(-100, 100, -50, 100));
    }

    function test_bothNegativeMoreUnderwater() public view {
        assertFalse(h.healthImproved(-100, 100, -150, 100));
    }

    function test_bothNegativeEqualRatio() public view {
        assertFalse(h.healthImproved(-20, 40, -10, 20));
    }

    function test_zeroValueIsDenomOne() public view {
        assertTrue(h.healthImproved(1, 0, 2, 0));
        assertFalse(h.healthImproved(2, 0, 1, 0));
    }

    function test_zeroAfterFromNegativeBefore() public view {
        assertTrue(h.healthImproved(type(int256).min, 1, 0, 1));
    }

    function test_int256MinDoesNotRevertAndPreservesOrder() public view {
        int256 min = type(int256).min;
        assertTrue(h.healthImproved(min, 1, min + 1, 1));
        assertFalse(h.healthImproved(min + 1, 1, min, 1));
        assertFalse(h.healthImproved(min, 1, min, 1));
    }

    function test_largePositiveDoesNotRevert() public view {
        int256 max = type(int256).max;
        assertTrue(h.healthImproved(max - 1, type(uint256).max, max, type(uint256).max));
        assertFalse(h.healthImproved(max, 1, max - 1, 1));
    }

    function testFuzz_healthImproved_matchesOracle(
        int256 equityBefore,
        uint256 valBefore,
        int256 equityAfter,
        uint256 valAfter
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
            improved = cmp > 0;
        }

        assertEq(h.healthImproved(equityBefore, valBefore, equityAfter, valAfter), improved);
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
}
