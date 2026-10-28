// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { Test } from "forge-std/Test.sol";
import { PerpLiquidationLogic } from "src/libraries/PerpLiquidationLogic.sol";

contract HealthRatioTest is Test {
    // Happy paths

    function test_healthImproved_Int256MinDoesNotRevertAndPreservesOrder() public pure {
        int256 min = type(int256).min;
        assertTrue(PerpLiquidationLogic.healthImproved(min, 1, min + 1, 1));
        assertFalse(PerpLiquidationLogic.healthImproved(min + 1, 1, min, 1));
        assertFalse(PerpLiquidationLogic.healthImproved(min, 1, min, 1));
    }

    function test_healthImproved_LargePositiveDoesNotRevert() public pure {
        int256 max = type(int256).max;
        assertTrue(PerpLiquidationLogic.healthImproved(max - 1, type(uint256).max, max, type(uint256).max));
        assertFalse(PerpLiquidationLogic.healthImproved(max, 1, max - 1, 1));
    }

    function test_healthImproved_TinyPositiveImprovement() public pure {
        assertTrue(PerpLiquidationLogic.healthImproved(1_500_000, 2e6, 1_500_001, 2e6));
    }

    function test_healthImproved_TinyPositiveWorsening() public pure {
        assertFalse(PerpLiquidationLogic.healthImproved(1_500_001, 2e6, 1_500_000, 2e6));
    }

    function test_healthImproved_EqualRatios() public pure {
        assertFalse(PerpLiquidationLogic.healthImproved(20, 40, 10, 20));
    }

    function test_healthImproved_SignRecovery() public pure {
        assertTrue(PerpLiquidationLogic.healthImproved(-5, 50, 0, 100));
    }

    function test_healthImproved_SignCollapse() public pure {
        assertFalse(PerpLiquidationLogic.healthImproved(5, 50, -1, 100));
    }

    function test_healthImproved_BothNegativeLessUnderwater() public pure {
        assertTrue(PerpLiquidationLogic.healthImproved(-100, 100, -50, 100));
    }

    function test_healthImproved_BothNegativeMoreUnderwater() public pure {
        assertFalse(PerpLiquidationLogic.healthImproved(-100, 100, -150, 100));
    }

    function test_healthImproved_BothNegativeEqualRatio() public pure {
        assertFalse(PerpLiquidationLogic.healthImproved(-20, 40, -10, 20));
    }

    function test_healthImproved_ZeroValueIsDenomOne() public pure {
        assertTrue(PerpLiquidationLogic.healthImproved(1, 0, 2, 0));
        assertFalse(PerpLiquidationLogic.healthImproved(2, 0, 1, 0));
    }

    function test_healthImproved_ZeroAfterFromNegativeBefore() public pure {
        assertTrue(PerpLiquidationLogic.healthImproved(type(int256).min, 1, 0, 1));
    }
}
