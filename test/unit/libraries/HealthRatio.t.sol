// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {PerpLogic} from "../../../src/libraries/PerpLogic.sol";
import {SignedFixedPointMathLib} from "../../../src/libraries/SignedFixedPointMathLib.sol";

contract HealthRatioHarness {
    function healthImproved(int256 equityBefore, uint256 valBefore, int256 equityAfter, uint256 valAfter)
        external
        pure
        returns (bool)
    {
        return PerpLogic.healthImproved(equityBefore, valBefore, equityAfter, valAfter);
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

contract HealthRatioTest is Test {
    HealthRatioHarness internal h;

    function setUp() public {
        h = new HealthRatioHarness();
    }

    function testFuzz_healthImprovedIsStrict(
        int256 equityBefore,
        uint256 valBefore,
        int256 equityAfter,
        uint256 valAfter
    ) public view {
        assertEq(
            h.healthImproved(equityBefore, valBefore, equityAfter, valAfter),
            h.healthRatioImproved(equityAfter, valAfter, equityBefore, valBefore, true)
        );
    }

    function test_tinyPositiveImprovement() public view {
        assertTrue(h.healthRatioImproved(1_500_001, 2e6, 1_500_000, 2e6, true));
        assertTrue(h.healthRatioImproved(1_500_001, 2e6, 1_500_000, 2e6, false));
        assertTrue(h.healthImproved(1_500_000, 2e6, 1_500_001, 2e6));
    }

    function test_tinyPositiveWorsening() public view {
        assertFalse(h.healthRatioImproved(1_500_000, 2e6, 1_500_001, 2e6, true));
        assertFalse(h.healthRatioImproved(1_500_000, 2e6, 1_500_001, 2e6, false));
        assertFalse(h.healthImproved(1_500_001, 2e6, 1_500_000, 2e6));
    }

    function test_equalRatios() public view {
        assertFalse(h.healthRatioImproved(10, 20, 20, 40, true));
        assertTrue(h.healthRatioImproved(10, 20, 20, 40, false));
        assertFalse(h.healthImproved(20, 40, 10, 20));
    }

    function test_signRecovery() public view {
        assertTrue(h.healthRatioImproved(0, 100, -1, 100, true));
        assertTrue(h.healthRatioImproved(1, 100, -5, 50, false));
        assertTrue(h.healthImproved(-5, 50, 0, 100));
    }

    function test_signCollapse() public view {
        assertFalse(h.healthRatioImproved(-1, 100, 0, 100, true));
        assertFalse(h.healthRatioImproved(-1, 100, 5, 50, false));
        assertFalse(h.healthImproved(5, 50, -1, 100));
    }

    function test_bothNegativeLessUnderwater() public view {
        assertTrue(h.healthRatioImproved(-50, 100, -100, 100, true));
        assertTrue(h.healthImproved(-100, 100, -50, 100));
    }

    function test_bothNegativeMoreUnderwater() public view {
        assertFalse(h.healthRatioImproved(-150, 100, -100, 100, true));
        assertFalse(h.healthImproved(-100, 100, -150, 100));
    }

    function test_bothNegativeEqualRatio() public view {
        assertFalse(h.healthRatioImproved(-10, 20, -20, 40, true));
        assertTrue(h.healthRatioImproved(-10, 20, -20, 40, false));
    }

    function test_zeroValueIsDenomOne() public view {
        assertTrue(h.healthRatioImproved(2, 0, 1, 0, true));
        assertFalse(h.healthRatioImproved(1, 0, 2, 0, true));
        assertTrue(h.healthImproved(1, 0, 2, 0));
    }

    function test_zeroAfterFromNegativeBefore() public view {
        assertTrue(h.healthRatioImproved(0, 1, type(int256).min, 1, true));
        assertTrue(h.healthImproved(type(int256).min, 1, 0, 1));
    }

    function test_int256MinDoesNotRevertAndPreservesOrder() public view {
        int256 min = type(int256).min;
        assertTrue(h.healthRatioImproved(min + 1, 1, min, 1, true));
        assertFalse(h.healthRatioImproved(min, 1, min + 1, 1, true));
        assertFalse(h.healthRatioImproved(min, 1, min, 1, true));
        assertTrue(h.healthRatioImproved(min, 1, min, 1, false));
        assertTrue(h.healthImproved(min, 1, min + 1, 1));
    }

    function test_largePositiveDoesNotRevert() public view {
        int256 max = type(int256).max;
        assertTrue(h.healthRatioImproved(max, 1, max - 1, 1, true));
        assertFalse(h.healthRatioImproved(max - 1, 1, max, 1, true));
        assertTrue(h.healthImproved(max - 1, type(uint256).max, max, type(uint256).max));
    }
}
