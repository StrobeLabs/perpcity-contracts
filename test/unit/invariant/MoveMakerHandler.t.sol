// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { Test } from "forge-std/Test.sol";
import { Maker } from "src/libraries/Structs.sol";
import { Perp } from "src/Perp.sol";
import { WithdrawalController } from "src/WithdrawalController.sol";
import { EchidnaTester } from "./../../invariant/EchidnaTester.sol";
import { Store } from "./../../invariant/Store/Store.sol";

contract MoveMakerReplayHarness is EchidnaTester {
    function market() external view returns (Perp) {
        return perp;
    }

    function book() external view returns (Store) {
        return store;
    }
}

contract MoveMakerHandlerTest is Test {
    MoveMakerReplayHarness internal tester;
    Perp internal perp;
    Store internal store;

    function setUp() public {
        tester = new MoveMakerReplayHarness();
        perp = tester.market();
        store = tester.book();
        tester.openMaker(0, 3000e6, 1e8, 0, 0, 1);
        assertEq(store.activePositions().length, 1, "fixture must open a maker");
    }

    // Happy paths

    function test_moveHandler_PreservesBookThroughRepeatedMoves() public {
        uint256 posId = store.activePositions()[0];
        uint256 totalIn = store.totalUsdcIn();
        tester.moveMaker(0, 0, 0, 1e8, 10e6, 0);
        Maker memory first = perp.makerDetails(posId);
        assertEq(first.tickLower, 36_870, "move handler must succeed");
        assertEq(first.tickUpper, 40_950);
        assertEq(store.totalUsdcIn(), totalIn + 10e6, "handler records the deposit once");
        assertEq(store.totalUsdcOut(), 0);
        assertEq(store.fundingSettlementCount(), 1);
        assertEq(store.settledFunding(), 0);
        _assertProperties();
        tester.moveMaker(0, 0, 0, 1e8, 0, 0);
        assertEq(perp.makerDetails(posId).tickUpper, first.tickUpper + 30, "second move must succeed");
        assertEq(store.openCallCount(), 1);
        assertEq(store.activePositions().length, 1);
        assertEq(store.swapCount(), 4, "both legs counted for each move");
        _assertProperties();
    }

    function test_moveHandler_RangeSeedIsIndependentOfPosition() public {
        tester.openMaker(1, 3000e6, 1e8, 0, 0, 1);
        assertEq(store.activePositions().length, 2);
        uint256 posId = store.activePositions()[0];
        // With two positions, index 0 cannot select the above-price slot through posSeed % 6.
        tester.moveMaker(0, 0, 0, 1e8, 0, 3);
        Maker memory moved = perp.makerDetails(posId);
        assertEq(moved.tickLower, 40_950);
        assertEq(moved.tickUpper, 44_700);
        _assertProperties();
    }

    function test_moveHandler_QueuedWithdrawalIsObserved() public {
        WithdrawalController c = WithdrawalController(perp.withdrawalController());
        tester.pauseReleases();
        tester.moveMaker(0, 0, 0, 1e8, -int128(1e6), 0);
        assertEq(c.totalReserved(), 1e6, "move queued the payout");
        assertEq(store.totalUsdcOut(), 0, "queued collateral remains in custody");
        _assertProperties();
    }

    // Helpers

    function _assertProperties() internal view {
        assertTrue(tester.echidna_accountingFlowsMatch(), "flow observers");
        assertTrue(tester.echidna_noUnexpectedRevert(), "allowed errors");
        assertTrue(tester.echidna_solvency(), "solvency");
        assertTrue(tester.echidna_usdcConserved(), "custody");
        assertTrue(tester.echidna_tradingInventoryConserved(), "raw inventory");
        assertTrue(tester.echidna_fundingConserved(), "funding conservation");
        assertTrue(tester.echidna_fundingStateMatchesPositions(), "funding ledger");
        assertTrue(tester.echidna_utilizationConserved(), "utilization");
        assertTrue(tester.echidna_economicCapacityMatchesPositions(), "economic capacity");
        assertTrue(tester.echidna_physicalCapacityGeqOi(), "coverage");
        assertTrue(tester.echidna_physicalLedgerMatchesLiveReference(), "maker capacity reference");
        assertTrue(tester.echidna_physicalLedgerMatchesPoolTraversal(), "pool capacity reference");
        assertTrue(tester.echidna_activePositionsHaveOwners(), "owner book");
        assertTrue(tester.echidna_oiMatchesPositions(), "open interest");
    }
}
