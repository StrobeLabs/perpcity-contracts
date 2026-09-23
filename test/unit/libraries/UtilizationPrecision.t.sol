// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {PerpLogic} from "../../../src/libraries/PerpLogic.sol";
import {Fees} from "../../../src/modules/Fees.sol";
import {E6} from "../../../src/libraries/Constants.sol";

contract UtilizationPrecisionTest is Test {
    uint256 internal constant TARGET_UTILIZATION = 0.8e18;
    uint256 internal constant SLOPE_BEFORE_TARGET = 0.0125e18;
    uint256 internal constant SLOPE_AFTER_TARGET = 0.45e18;

    Fees internal curveFees;

    function setUp() public {
        curveFees = new Fees(
            address(this),
            0,
            0,
            Fees.LpFeeConfig({startFee: 0, targetFee: 0, liquidityDecay: 1, volatilityScaler: 0, maxFeeMultiplier: E6}),
            TARGET_UTILIZATION,
            SLOPE_BEFORE_TARGET,
            SLOPE_AFTER_TARGET,
            0
        );
    }

    function test_utilization_FloorsToE6Bucket() public pure {
        assertEq(PerpLogic.utilization(333_333, 1_000_000), 333_333, "exact E6 bucket changed");
        assertEq(PerpLogic.utilization(1, 3), 333_333, "non-exact ratio was not floored");
    }

    function test_utilization_PositiveSubPpmUtilizationIsZero() public view {
        uint256 utilization = PerpLogic.utilization(1, 1_000_001);
        assertEq(utilization, 0, "sub-ppm utilization must occupy the zero bucket");

        (uint64 rate,) = curveFees.utilFees(utilization, 0);
        (uint64 zeroUtilizationFee,) = curveFees.utilFees(0, 0);
        assertEq(rate, zeroUtilizationFee, "sub-ppm utilization did not use the zero rate");
    }

    function test_utilization_RatiosInSameBucketUseSameCurveRate() public view {
        (uint64 exact,) = curveFees.utilFees(PerpLogic.utilization(333_333, 1_000_000), 0);
        (uint64 nonExact,) = curveFees.utilFees(PerpLogic.utilization(1, 3), 0);
        (uint64 expected,) = curveFees.utilFees(333_333, 0);

        assertEq(exact, expected, "exact bucket fee mismatch");
        assertEq(nonExact, expected, "same bucket produced a different fee");
    }

    function test_utilization_ZeroCapacityUsesFullUtilization() public view {
        uint256 utilization = PerpLogic.utilization(1, 0);
        assertEq(utilization, E6, "zero capacity must use the full bucket");

        (uint64 rate,) = curveFees.utilFees(utilization, 0);
        (uint64 fullUtilizationFee,) = curveFees.utilFees(E6, 0);
        assertEq(rate, fullUtilizationFee, "zero capacity did not use the full rate");
    }
}
