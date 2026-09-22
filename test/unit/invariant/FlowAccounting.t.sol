// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {EchidnaTester} from "../../invariant/EchidnaTester.sol";
import {StdAssertions} from "forge-std/StdAssertions.sol";

contract FlowAccountingTest is EchidnaTester, StdAssertions {
    /// @notice Swaps, margin changes, closes and fee collection agree with the shadow flow model.
    function test_marginSwapAndPayoutFlows() public {
        openMaker(0, 1000e6, 1e8, 0, 0, 0);
        openMaker(1, 1000e6, 1e8, 0, 0, 0);
        openTaker(2, 20e6, 0.1e6);
        adjustTaker(2, 5e6, 0, false);
        adjustTaker(2, -1e6, 0, false);
        adjustTaker(8, 0, 0, true);
        collectCreatorFees(0);
        collectProtocolFees(1);
        assertEq(store.openCallCount(), 3);
        assertEq(store.activePositions().length, 2);
        _assertFlows();
    }

    /// @notice Realized insolvency and subsequent donation repayments reconcile without event cheatcodes.
    function test_badDebtAndRepaymentFlows() public {
        createBadDebtScenario(0, 1);
        assertGt(perp.solvencyState().badDebt, 0);
        _assertFlows();
        donate(100e6);
        assertEq(perp.solvencyState().badDebt, 0);
        _assertFlows();
    }

    /// @notice Escrow creation, claim reductions and release count only actual wallet payouts as exits.
    function test_queuedPayoutAndReductionFlows() public {
        openMaker(0, 1000e6, 1e8, 0, 0, 0);
        lowerRateLimit(0, 0);
        adjustMaker(1, -10e6, 0);
        assertEq(controller.nextClaimId(), 2);
        pauseClaim(0);
        reduceClaim(0, 1e6);
        _assertFlows();
        unpauseClaim(0);
        advanceTime(1 hours);
        release(0);
        assertEq(store.releaseCallCount(), 1);
        _assertFlows();
    }

    function _assertFlows() private view {
        assertFalse(unexpectedRevert);
        assertFalse(flowMismatch, "shadow accounting disagrees with market");
        assertTrue(echidna_realizedDeficitsReconcile());
        assertTrue(echidna_usdcConserved());
        assertTrue(echidna_solvency());
    }
}
