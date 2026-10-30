// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { Base } from "../../Base.sol";

contract HealthRatioTest is Base {
    // Happy paths

    function test_healthImproved_Int256MinDoesNotRevertAndPreservesOrder() public view {
        int256 min = type(int256).min;
        assertTrue(perp.healthImproved(min, 1, min + 1, 1));
        assertFalse(perp.healthImproved(min + 1, 1, min, 1));
        assertFalse(perp.healthImproved(min, 1, min, 1));
    }

    function test_healthImproved_LargePositiveDoesNotRevert() public view {
        int256 max = type(int256).max;
        assertTrue(perp.healthImproved(max - 1, type(uint256).max, max, type(uint256).max));
        assertFalse(perp.healthImproved(max, 1, max - 1, 1));
    }

    function test_healthImproved_TinyPositiveImprovement() public view {
        assertTrue(perp.healthImproved(1_500_000, 2e6, 1_500_001, 2e6));
    }

    function test_healthImproved_TinyPositiveWorsening() public view {
        assertFalse(perp.healthImproved(1_500_001, 2e6, 1_500_000, 2e6));
    }

    function test_healthImproved_EqualRatios() public view {
        assertFalse(perp.healthImproved(20, 40, 10, 20));
    }

    function test_healthImproved_SignRecovery() public view {
        assertTrue(perp.healthImproved(-5, 50, 0, 100));
    }

    function test_healthImproved_SignCollapse() public view {
        assertFalse(perp.healthImproved(5, 50, -1, 100));
    }

    function test_healthImproved_BothNegativeLessUnderwater() public view {
        assertTrue(perp.healthImproved(-100, 100, -50, 100));
    }

    function test_healthImproved_BothNegativeMoreUnderwater() public view {
        assertFalse(perp.healthImproved(-100, 100, -150, 100));
    }

    function test_healthImproved_BothNegativeEqualRatio() public view {
        assertFalse(perp.healthImproved(-20, 40, -10, 20));
    }

    function test_healthImproved_ZeroValueIsDenomOne() public view {
        assertTrue(perp.healthImproved(1, 0, 2, 0));
        assertFalse(perp.healthImproved(2, 0, 1, 0));
    }

    function test_healthImproved_ZeroAfterFromNegativeBefore() public view {
        assertTrue(perp.healthImproved(type(int256).min, 1, 0, 1));
    }
}
