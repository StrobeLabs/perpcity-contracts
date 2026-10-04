// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {EchidnaTester} from "../../invariant/EchidnaTester.sol";

contract UtilizationRoutingTest is EchidnaTester, Test {
    /// @dev A two-sided interval can carry one atom beyond the sum of its separately floored side shares.
    function test_twoSidedUtilizationRoundingDoesNotFlagMaker() public {
        exerciseLiquidationPaths(0);
        openTaker(2, 0, -39844);
        assertEq(store.activePositions().length, 4);

        advanceTime(43236);
        probeUtilizationRouting();

        assertGt(store.utilizationAccrualCount(), 0);
        assertEq(store.utilizationObservationFailures(), 0);
        assertTrue(echidna_makerUtilizationMatchesCapacityShare(), "maker allocation should respect combined rounding");
    }
}
