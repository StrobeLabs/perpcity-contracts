// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {PerpLogic} from "../../../src/libraries/PerpLogic.sol";

contract CapLiqFeeHarness {
    function capLiqFee(uint256 nominal, int256 equityBeforeReward) external pure returns (uint256) {
        return PerpLogic.capLiqFee(nominal, equityBeforeReward);
    }
}

contract CapLiqFeeTest is Test {
    CapLiqFeeHarness internal harness;

    function setUp() public {
        harness = new CapLiqFeeHarness();
    }

    function test_capLiqFee_NegativeEquityPaysZero() public view {
        assertEq(harness.capLiqFee(50e6, -1), 0);
        assertEq(harness.capLiqFee(50e6, type(int256).min), 0);
    }

    function test_capLiqFee_ZeroEquityPaysZero() public view {
        assertEq(harness.capLiqFee(50e6, 0), 0);
        assertEq(harness.capLiqFee(0, 0), 0);
    }

    function test_capLiqFee_EquityBelowNominalPaysEquity() public view {
        assertEq(harness.capLiqFee(50e6, 30e6), 30e6);
        assertEq(harness.capLiqFee(50e6, 1), 1);
    }

    function test_capLiqFee_SufficientEquityPaysNominal() public view {
        assertEq(harness.capLiqFee(50e6, 50e6), 50e6);
        assertEq(harness.capLiqFee(50e6, 80e6), 50e6);
        assertEq(harness.capLiqFee(0, 80e6), 0);
    }

    function testFuzz_capLiqFee_RewardDoesNotIncreaseBadDebt(uint256 nominal, int256 equity) public view {
        if (equity == type(int256).min) equity += 1;
        uint256 paid = harness.capLiqFee(nominal, equity);
        int256 remainingWithReward = equity - int256(paid);
        uint256 badWithReward = remainingWithReward >= 0 ? 0 : uint256(-remainingWithReward);
        uint256 badWithoutReward = equity >= 0 ? 0 : uint256(-equity);
        assertLe(badWithReward, badWithoutReward);
        assertLe(paid, nominal);
        if (equity <= 0) assertEq(paid, 0);
        else assertLe(paid, uint256(equity));
    }
}
