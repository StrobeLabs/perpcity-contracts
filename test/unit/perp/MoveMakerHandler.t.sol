// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {EchidnaTester} from "../../invariant/EchidnaTester.sol";
import {Store} from "../../invariant/Store/Store.sol";
import {Perp} from "src/Perp.sol";
import {WithdrawalController} from "src/WithdrawalController.sol";
import {Maker} from "src/libraries/Structs.sol";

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

    function test_moveHandler_PreservesBookThroughRepeatedMoves() public {
        uint256 posId = store.activePositions()[0];
        uint256 next = perp.nextPosId();
        address owner = perp.positionOwner(posId);
        tester.moveMaker(0, 0, 0, 1e8, 10e6, 0);
        Maker memory first = perp.makerDetails(posId);
        assertEq(first.tickLower, 36870, "move handler must succeed");
        assertEq(first.tickUpper, 40950);
        _assertProperties();
        tester.advanceTime(1 hours);
        tester.moveMaker(0, 0, 0, 1e8, 0, 0);
        assertEq(perp.makerDetails(posId).tickUpper, first.tickUpper + 30, "second move must succeed");
        assertEq(perp.nextPosId(), next);
        assertEq(perp.positionOwner(posId), owner);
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
        assertEq(moved.tickLower, 40950);
        assertEq(moved.tickUpper, 44700);
        _assertProperties();
    }

    function test_moveHandler_QueuedWithdrawalIsObserved() public {
        WithdrawalController c = WithdrawalController(perp.withdrawalController());
        tester.pauseReleases();
        uint256 before = perp.solvencyState().totalMargin;
        tester.moveMaker(0, 0, 0, 1e8, -int128(1e6), 0);
        assertEq(perp.makerDetails(store.activePositions()[0]).tickLower, 36870);
        assertEq(c.totalReserved(), 1e6);
        assertEq(perp.solvencyState().totalMargin, before - 1e6);
        assertEq(store.totalUsdcOut(), 0, "queued collateral remains in custody");
        _assertProperties();
    }
}
