// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { Test } from "forge-std/Test.sol";
import { Maker, Position, PositionPreview, Rates, SolvencyState } from "src/libraries/Structs.sol";
import { Perp } from "src/Perp.sol";
import { PerpProperties } from "./../../invariant/properties/PerpProperties.sol";
import { Store } from "./../../invariant/Store/Store.sol";

/// @dev Exercises the actual invariant predicates against synthetic preview snapshots. No market is deployed.
contract FundingClaimPropertiesHarness is PerpProperties {
    constructor(Perp previewSource, Store accountingStore) {
        perp = previewSource;
        store = accountingStore;
    }

    function fundingCovered() external view returns (bool) {
        return property_fundingConserved();
    }

    function equityCovered() external view returns (bool) {
        return property_activeEquityCovered();
    }
}

contract FundingClaimPropertiesTest is Test {
    Store internal store;
    Perp internal previewSource;
    FundingClaimPropertiesHarness internal harness;

    function setUp() public {
        previewSource = Perp(makeAddr("previewSource"));
        vm.etch(address(previewSource), hex"00");
        vm.mockCall(
            address(previewSource), abi.encodeWithSelector(Perp.readBeaconIndex.selector), abi.encode(uint128(1))
        );
        vm.mockCall(
            address(previewSource),
            abi.encodeWithSelector(Perp.poolState.selector),
            abi.encode(int24(0), uint160(1), uint256(0), uint128(0))
        );
        Rates memory rates;
        rates.lastTouch = uint40(block.timestamp);
        vm.mockCall(address(previewSource), abi.encodeWithSelector(Perp.rates.selector), abi.encode(rates));
        store = new Store();
        harness = new FundingClaimPropertiesHarness(previewSource, store);
        _backing(100, 0);
    }

    // Reverts

    function test_coverageChecks_Reverts_UnexpectedPreviewFailure() public {
        store.addPosition(1);
        bytes memory failure = abi.encodeWithSignature("UnexpectedPreviewFailure()");
        vm.mockCallRevert(address(previewSource), abi.encodeCall(Perp.previewPosition, (1)), failure);
        vm.expectRevert(failure);
        harness.fundingCovered();
        vm.expectRevert(failure);
        harness.equityCovered();
    }

    // Happy paths

    function test_coverageChecks_EmptyLedgerIsCovered() public view {
        assertTrue(harness.fundingCovered());
        assertTrue(harness.equityCovered());
    }

    function test_fundingConserved_IncludesSettlementsAndPendingAssessments() public {
        store.recordSettledFunding(-100);
        _position(1, 100, 0, 100);
        assertTrue(harness.fundingCovered(), "pending payer backs historical receipt");

        _position(1, 100, 0, 98);
        assertFalse(harness.fundingCovered(), "historical receipts cannot be omitted");
    }

    function test_fundingConserved_StillChecksFullyClosedPositions() public {
        _position(1, 0, 0, 0);
        store.recordSettledFunding(-2);
        store.closePosition(1);
        assertFalse(harness.fundingCovered(), "an empty active set must not erase settled shortfalls");
    }

    function test_fundingConserved_PermitsProtocolSurplus() public {
        store.recordSettledFunding(100);
        _position(1, 0, 0, -96);
        assertTrue(harness.fundingCovered());
    }

    function test_fundingConserved_StillBoundsProtocolSurplus() public {
        store.recordSettledFunding(100);
        _position(1, 0, 0, -90);
        assertFalse(harness.fundingCovered());
    }

    function test_fundingConserved_ToleranceDoesNotGrowWithHistoryOrPositionCount() public {
        store.recordSettledFunding(-1);
        assertTrue(harness.fundingCovered(), "one quote atom is tolerated");
        store.recordSettledFunding(-1);
        for (uint256 i = 1; i <= 16; i++) {
            _position(i, 0, 0, 0);
            store.recordSettledFunding(0);
        }
        assertFalse(harness.fundingCovered(), "more positions or settlements must not enlarge tolerance");
    }

    function test_activeEquityCovered_IncludesNegativeUnrealizedPnl() public {
        _position(1, 150, -50, 0);
        assertTrue(harness.equityCovered(), "settled margin alone overstates the claim");
    }

    function test_activeEquityCovered_IncludesPositiveUnrealizedPnl() public {
        _position(1, 100, 2, 0);
        assertFalse(harness.equityCovered(), "unrealized gains are still claims");
    }

    function test_activeEquityCovered_KeepsNegativeCounterpartyEquity() public {
        _position(1, 110, 0, 0);
        _position(2, 0, -10, 0);
        assertTrue(harness.equityCovered(), "signed losses must remain in the aggregate");
    }

    function test_activeEquityCovered_IncludesRecognisedBadDebtInBacking() public {
        _backing(100, 20);
        _position(1, 120, 0, 0);
        assertTrue(harness.equityCovered());
        _position(1, 122, 0, 0);
        assertFalse(harness.equityCovered());
    }

    function test_activeEquityCovered_ToleranceIsOneAtomForTheWholePerp() public {
        _position(1, 101, 0, 0);
        assertTrue(harness.equityCovered());
        _position(2, 1, 0, 0);
        assertFalse(harness.equityCovered(), "allowance is not per position");
    }

    function test_coverageChecks_UnreadableBeaconDefersChecks() public {
        vm.mockCallRevert(
            address(previewSource), abi.encodeWithSelector(Perp.readBeaconIndex.selector), abi.encode("unreadable")
        );
        store.recordSettledFunding(-100);
        _position(1, 1000, 0, 0);
        assertTrue(harness.fundingCovered());
        assertTrue(harness.equityCovered());
    }

    // Helpers

    function _position(uint256 id, int256 settledMargin, int256 pnl, int256 pendingFunding) internal {
        PositionPreview memory preview;
        preview.settledMargin = settledMargin;
        preview.unrealizedPnl = pnl;
        preview.equity = settledMargin + pnl;
        preview.pendingFunding = pendingFunding;
        vm.mockCall(address(previewSource), abi.encodeCall(Perp.previewPosition, (id)), abi.encode(preview));
        Position memory position;
        Maker memory maker;
        vm.mockCall(address(previewSource), abi.encodeCall(Perp.positions, (id)), abi.encode(position));
        vm.mockCall(address(previewSource), abi.encodeCall(Perp.makerDetails, (id)), abi.encode(maker));
        store.addPosition(id);
    }

    function _backing(uint128 margin, uint128 badDebt) internal {
        vm.mockCall(
            address(previewSource),
            abi.encodeCall(Perp.solvencyState, ()),
            abi.encode(SolvencyState({ totalMargin: margin, badDebt: badDebt }))
        );
    }
}
