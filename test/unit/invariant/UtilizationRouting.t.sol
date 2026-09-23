// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {EchidnaTester} from "../../invariant/EchidnaTester.sol";
import {StdAssertions} from "forge-std/StdAssertions.sol";
import {Perp} from "src/Perp.sol";
import {OpenTakerParams} from "src/libraries/Structs.sol";

/// @dev Pins committed-claim observation and both asymmetric utilization probes in the stateful harness.
contract UtilizationRoutingHarnessTest is EchidnaTester, StdAssertions {
    function test_allocationBounds_rejectConservedMisrouting() public pure {
        uint256 expected = 100;
        uint256 floorAllowance = 11;
        uint256 overpaid = 111;
        uint256 underpaid = 89;

        assertEq(overpaid + underpaid, 2 * expected);
        assertFalse(_withinUtilizationBounds(overpaid, expected, floorAllowance));
        assertTrue(_withinUtilizationBounds(underpaid, expected, floorAllowance));
        assertTrue(_withinUtilizationBounds(expected + 1, expected, floorAllowance));
    }

    function test_conservationBounds_areDirectional() public pure {
        assertTrue(_utilizationReconciles(200, 178, 22, 2));
        assertFalse(_utilizationReconciles(200, 177, 22, 2));
        assertTrue(_utilizationReconciles(200, 202, 22, 2));
        assertFalse(_utilizationReconciles(200, 203, 22, 2));
    }

    function test_failedMarketAction_stillCommitsAndObservesElapsedUtilization() public {
        openMaker(0, 1000e6, 1e8, 0, 0, 0);
        openTaker(1, 20e6, 0.01e6);
        advanceTime(1 hours);

        uint40 lastTouchBefore = perp.rates().lastTouch;
        uint256 claimedBefore = store.makerUtilClaimed();
        caller = actors.pick(2);
        OpenTakerParams memory invalid;
        invalid.holder = caller;
        (bool success,) = _call(address(perp), abi.encodeCall(Perp.openTaker, (invalid)));

        assertFalse(success, "the requested zero-margin open must revert");
        assertGt(perp.rates().lastTouch, lastTouchBefore, "the dedicated touch must commit independently");
        assertGt(store.makerUtilClaimed(), claimedBefore, "the harness must observe committed maker growth");
        assertEq(store.utilizationObservationFailures(), 0);
    }

    function test_probeUtilizationRouting_checksBothSidesFromCommittedClaims() public {
        openMaker(0, 1000e6, 1e8, 39000, 39120, 5);
        openMaker(1, 1000e6, 1e8, 39150, 39300, 5);
        openMaker(2, 1000e6, 1e8, 0, 0, 0);
        openTaker(2, 20e6, 0.01e6);
        openTaker(3, 20e6, -0.01e6);

        uint256 longChecksBefore = store.longUtilExclusionChecks();
        uint256 shortChecksBefore = store.shortUtilExclusionChecks();
        probeUtilizationRouting();

        assertGt(store.longUtilExclusionChecks(), longChecksBefore, "long-only probe must score zero contributors");
        assertGt(store.shortUtilExclusionChecks(), shortChecksBefore, "short-only probe must score zero contributors");
        assertGt(store.makerUtilClaimed(), 0, "claims must come from committed fee growth");
        assertEq(store.longUtilExclusionViolations(), 0);
        assertEq(store.shortUtilExclusionViolations(), 0);
        assertEq(store.makerUtilAllocationViolations(), 0);
        assertEq(store.utilizationObservationFailures(), 0);
        assertEq(address(perp.modules().fees), address(baseFees), "probe must restore the configured fee module");
        assertFalse(unexpectedRevert);
    }
}
