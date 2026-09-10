// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {StdAssertions} from "forge-std/StdAssertions.sol";
import {EchidnaTester} from "../../invariant/EchidnaTester.sol";
import {HandlerBase} from "../../invariant/handlers/HandlerBase.sol";

/// @dev Exposes the band decision so its three cases can be pinned without a market.
contract BandDecisionHarness is HandlerBase {
    function respected(uint160 preSqrt, uint256 sqrtMin, uint256 sqrtMax, uint160 postSqrt)
        external
        pure
        returns (bool)
    {
        return _bandRespected(BandCheck({armed: true, preSqrt: preSqrt, sqrtMin: sqrtMin, sqrtMax: sqrtMax}), postSqrt);
    }
}

/// @dev The P9 rule on sqrt prices, with the band at [90, 110] around a mark of 100.
contract BandDecisionTest is Test {
    uint256 internal constant MIN = 90;
    uint256 internal constant MAX = 110;

    BandDecisionHarness internal harness;

    function setUp() public {
        harness = new BandDecisionHarness();
    }

    function test_insideStaysInside() public view {
        assertTrue(harness.respected(100, MIN, MAX, 108));
        assertTrue(harness.respected(100, MIN, MAX, 90), "bounds are inclusive");
        assertTrue(harness.respected(100, MIN, MAX, 110), "bounds are inclusive");
        assertFalse(harness.respected(100, MIN, MAX, 112));
        assertFalse(harness.respected(100, MIN, MAX, 88));
    }

    function test_aboveTheBand_OnlyConvergesAndNeverPastTheFarBound() public view {
        assertTrue(harness.respected(120, MIN, MAX, 120), "a swap that does not move the price is admitted");
        assertTrue(harness.respected(120, MIN, MAX, 115), "partial convergence");
        assertTrue(harness.respected(120, MIN, MAX, 105), "re-entering the band");
        assertTrue(harness.respected(120, MIN, MAX, 92), "crossing the mark inside the far bound");
        assertTrue(harness.respected(120, MIN, MAX, 90), "landing on the far bound");
        assertFalse(harness.respected(120, MIN, MAX, 85), "crossing the far bound");
        assertFalse(harness.respected(120, MIN, MAX, 125), "moving away from the mark");
    }

    function test_belowTheBand_OnlyConvergesAndNeverPastTheFarBound() public view {
        assertTrue(harness.respected(80, MIN, MAX, 80), "a swap that does not move the price is admitted");
        assertTrue(harness.respected(80, MIN, MAX, 85), "partial convergence");
        assertTrue(harness.respected(80, MIN, MAX, 95), "re-entering the band");
        assertTrue(harness.respected(80, MIN, MAX, 108), "crossing the mark inside the far bound");
        assertTrue(harness.respected(80, MIN, MAX, 110), "landing on the far bound");
        assertFalse(harness.respected(80, MIN, MAX, 115), "crossing the far bound");
        assertFalse(harness.respected(80, MIN, MAX, 75), "moving away from the mark");
    }
}

/// @dev Drives the harness the way Echidna does and checks that the band postcondition is armed for taker swaps
/// only, scored only when the swap succeeds, and satisfied by the market. Handler seeds: rangeSeed 0 is the default
/// straddle; posSeed indexes the active positions in open order, and a multiple of 8 turns adjustTaker into a full
/// close, so the adjustment case opens two makers to put its taker at index 2 and reach it with seed 8.
contract BandCheckHarnessTest is EchidnaTester, StdAssertions {
    function test_openTaker_ScoresTheBand() public {
        openMaker(0, 1000e6, 1e8, 0, 0, 0);
        assertEq(store.bandChecks(), 0, "liquidity changes are not swaps");

        openTaker(1, 20e6, 0.1e6);

        assertEq(store.bandChecks(), 1, "the accepted taker open should have been scored");
        assertEq(store.bandViolations(), 0);
        assertFalse(unexpectedRevert);
        assertTrue(property_priceImpactBandRespected());
    }

    /// @dev Against a thin maker, a 0.3-perp buy runs out of range liquidity, so the open fails on an allowlisted
    /// error and the armed check is dropped rather than scored.
    function test_failedSwap_IsNotScored() public {
        openMaker(0, 1000e6, 1e7, 0, 0, 0);

        openTaker(1, 20e6, 0.3e6);

        assertEq(store.activePositions().length, 1, "the taker open should have failed");
        assertEq(store.bandChecks(), 0, "a failed swap must not be scored");
        assertFalse(unexpectedRevert);
    }

    /// @dev An index jump to $100 relocates the band to [67.5, 82.5] under the mock pricing while the amm still
    /// sits at $50: the sell moves away from the mark and is rejected before it can be scored, the buy converges
    /// and is scored as respected. Dropping the core's bound check would let the sell through and score a violation.
    function test_outOfBand_OnlyTheConvergingSwapIsScored() public {
        openMaker(0, 1000e6, 1e8, 0, 0, 0);
        moveIndex(INITIAL_INDEX * 2);

        openTaker(1, 20e6, -0.1e6);
        assertEq(store.activePositions().length, 1, "the sell away from the mark should have been rejected");
        assertEq(store.bandChecks(), 0, "a rejected swap is not scored");

        openTaker(1, 20e6, 0.1e6);
        assertEq(store.activePositions().length, 2, "the buy toward the mark should have been admitted");
        assertEq(store.bandChecks(), 1);
        assertEq(store.bandViolations(), 0);
        assertFalse(unexpectedRevert);
    }

    /// @dev Adjustments arm only when they swap: a pure margin change is not scored, a rejected reduction is not
    /// scored, and an admitted reduction and a full close are scored once each.
    function test_adjustTaker_ScoresOnlyAdmittedSwaps() public {
        openMaker(0, 1000e6, 1e8, 0, 0, 0);
        openMaker(1, 1000e6, 1e8, 0, 0, 0);
        openTaker(1, 20e6, 0.1e6);
        moveIndex(INITIAL_INDEX * 2);

        adjustTaker(2, 5e6, 0, false);
        assertEq(store.bandChecks(), 1, "a margin-only adjustment is not a swap");

        adjustTaker(2, 0, -0.05e6, true);
        assertEq(store.bandChecks(), 1, "the reduction sells away from the mark and is rejected");

        moveIndex(INITIAL_INDEX / 2);
        adjustTaker(2, 0, -0.05e6, true);
        adjustTaker(8, 0, 0, true);

        assertEq(store.bandChecks(), 3, "the reduction and the full close both converge and are scored");
        assertEq(store.activePositions().length, 2, "the full close should have exited the taker");
        assertEq(store.bandViolations(), 0);
        assertFalse(unexpectedRevert);
    }

    function test_createBadDebtScenario_ScoresBothSwaps() public {
        createBadDebtScenario(0, 1);

        assertEq(store.bandChecks(), 2, "the taker open and its liquidation are the scenario's two swaps");
        assertEq(store.bandViolations(), 0);
        assertFalse(unexpectedRevert);
    }
}
