// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { Test } from "forge-std/Test.sol";
import { PerpProperties } from "./properties/PerpProperties.sol";

contract EchidnaTester is PerpProperties {
    constructor() {
        setup();
        // Abort deployment if the VM cannot execute the same path used by every action handler.
        donate(1);
        require(store.totalUsdcIn() == 1 && perp.feeFund().insurance == 1, "handler startup probe failed");
    }

    /// @notice Independent flow predictions agree with the market accounting buckets.
    function echidna_accountingFlowsMatch() public view returns (bool) {
        return !flowMismatch;
    }

    function echidna_solvency() public view returns (bool) {
        return property_solvency();
    }

    function echidna_positiveIngressRespectsTvlCap() public view returns (bool) {
        return property_positiveIngressRespectsTvlCap();
    }

    function echidna_economicCapacityMatchesPositions() public view returns (bool) {
        return property_economicCapacityMatchesPositions();
    }

    function echidna_physicalCapacityGeqOi() public view returns (bool) {
        return property_physicalCapacityGeqOi();
    }

    function echidna_physicalLedgerMatchesLiveReference() public view returns (bool) {
        return property_physicalLedgerMatchesLiveReference();
    }

    function echidna_physicalLedgerMatchesPoolTraversal() public view returns (bool) {
        return property_physicalLedgerMatchesPoolTraversal();
    }

    function echidna_marginRatioOrdering() public view returns (bool) {
        return property_marginRatioOrdering();
    }

    function echidna_activePositionsHaveOwners() public view returns (bool) {
        return property_activePositionsHaveOwners();
    }

    function echidna_activePositionsHavePositiveMargin() public view returns (bool) {
        return property_activePositionsHavePositiveMargin();
    }

    function echidna_tickRangeValid() public view returns (bool) {
        return property_tickRangeValid();
    }

    function echidna_closedPositionsHaveNoOwner() public view returns (bool) {
        return property_closedPositionsHaveNoOwner();
    }

    function echidna_bucketAvailableLeqCapacity() public view returns (bool) {
        return property_bucketAvailableLeqCapacity();
    }

    function echidna_claimBookMatchesReserved() public view returns (bool) {
        return property_claimBookMatchesReserved();
    }

    function echidna_controllerCoversReserved() public view returns (bool) {
        return property_controllerCoversReserved();
    }

    function echidna_opensMatchNextPosId() public view returns (bool) {
        return property_opensMatchNextPosId();
    }

    function echidna_releasesBounded() public view returns (bool) {
        return property_releasesBounded();
    }

    function echidna_reducesBounded() public view returns (bool) {
        return property_reducesBounded();
    }

    function echidna_perpUsdcBoundedByIngress() public view returns (bool) {
        return property_perpUsdcBoundedByIngress();
    }

    function echidna_tradingInventoryConserved() public view returns (bool) {
        return property_tradingInventoryConserved();
    }

    /// @dev Ghost quote ledgers for Foundry replays. Not an Echidna entrypoint.
    function quoteGhosts() external view returns (int256 realized, int256 nonPool) {
        return (store.realizedQuote(), store.nonPoolQuote());
    }

    function echidna_realizedDeficitsReconcile() public view returns (bool) {
        return property_realizedDeficitsReconcile();
    }

    function echidna_badDebtExcludesInsurance() public view returns (bool) {
        return property_badDebtExcludesInsurance();
    }

    function echidna_nextPosIdNeverDecreases() public view returns (bool) {
        return property_nextPosIdNeverDecreases();
    }

    function echidna_oiMatchesPositions() public view returns (bool) {
        return property_oiMatchesPositions();
    }

    function echidna_utilizationConserved() public view returns (bool) {
        return property_utilizationConserved();
    }

    function echidna_zeroCapacityMakersExcludedFromUtilization() public view returns (bool) {
        return property_zeroCapacityMakersExcludedFromUtilization();
    }

    function echidna_makerUtilizationMatchesCapacityShare() public view returns (bool) {
        return property_makerUtilizationMatchesCapacityShare();
    }

    function echidna_usdcConserved() public view returns (bool) {
        return property_usdcConserved();
    }

    function echidna_claimSurplusCorrect() public view returns (bool) {
        return property_claimSurplusCorrect();
    }

    function echidna_poolPriceWithinSwapBand() public view returns (bool) {
        return property_poolPriceWithinSwapBand();
    }

    function echidna_closedPositionsAreEmpty() public view returns (bool) {
        return property_closedPositionsAreEmpty();
    }

    function echidna_makerTicksAligned() public view returns (bool) {
        return property_makerTicksAligned();
    }

    function echidna_cumulativesNeverDecrease() public view returns (bool) {
        return property_cumulativesNeverDecrease();
    }

    function echidna_claimsWellFormed() public view returns (bool) {
        return property_claimsWellFormed();
    }

    function echidna_claimTransitionsValid() public view returns (bool) {
        return property_claimTransitionsValid();
    }

    function echidna_closedNeverReactivated() public view returns (bool) {
        return property_closedNeverReactivated();
    }

    function echidna_fundingConserved() public view returns (bool) {
        return property_fundingConserved();
    }

    function echidna_fundingStateMatchesPositions() public view returns (bool) {
        return property_fundingStateMatchesPositions();
    }

    function echidna_activeEquityCovered() public view returns (bool) {
        return property_activeEquityCovered();
    }

    function echidna_noUnexpectedRevert() public view returns (bool) {
        return property_noUnexpectedRevert();
    }

    function echidna_priceImpactBandRespected() public view returns (bool) {
        return property_priceImpactBandRespected();
    }

    function echidna_valueWithinBalanceSheet() public view returns (bool) {
        return property_valueWithinBalanceSheet();
    }

    function unexpectedSelector() public view returns (bytes4) {
        return unexpectedRevertSelector;
    }
}

contract EchidnaPropertiesInvariantTest is Test {
    EchidnaTester internal tester;

    function setUp() public {
        tester = new EchidnaTester();
        bytes4[] memory selectors = new bytes4[](34);
        selectors[0] = tester.openMaker.selector;
        selectors[1] = tester.adjustMaker.selector;
        selectors[2] = tester.liquidateMaker.selector;
        selectors[3] = tester.backstopMaker.selector;
        selectors[4] = tester.openTaker.selector;
        selectors[5] = tester.adjustTaker.selector;
        selectors[6] = tester.liquidateTaker.selector;
        selectors[7] = tester.backstopTaker.selector;
        selectors[8] = tester.donate.selector;
        selectors[9] = tester.touch.selector;
        selectors[10] = tester.syncProtocolFee.selector;
        selectors[11] = tester.collectCreatorFees.selector;
        selectors[12] = tester.collectProtocolFees.selector;
        selectors[13] = tester.setPermissionlessDonationsEnabled.selector;
        selectors[14] = tester.lowerTvlCap.selector;
        selectors[15] = tester.setTvlCap.selector;
        selectors[16] = tester.createBadDebtScenario.selector;
        selectors[17] = tester.advanceTime.selector;
        selectors[18] = tester.moveIndex.selector;
        selectors[19] = tester.release.selector;
        selectors[20] = tester.pauseReleases.selector;
        selectors[21] = tester.unpauseReleases.selector;
        selectors[22] = tester.pauseClaim.selector;
        selectors[23] = tester.unpauseClaim.selector;
        selectors[24] = tester.reduceClaim.selector;
        selectors[25] = tester.lowerRateLimit.selector;
        selectors[26] = tester.increaseChallengeWindow.selector;
        selectors[27] = tester.setRateLimit.selector;
        selectors[28] = tester.setChallengeWindow.selector;
        selectors[29] = tester.moveMaker.selector;
        selectors[30] = tester.probeUtilizationRouting.selector;
        selectors[31] = tester.exerciseLiquidationPaths.selector;
        selectors[32] = tester.claimSurplus.selector;
        selectors[33] = tester.openNarrowMaker.selector;
        targetContract(address(tester));
        targetSelector(FuzzSelector({ addr: address(tester), selectors: selectors }));
    }

    function invariant_echidnaProperties() public view {
        assertEq(tester.unexpectedSelector(), bytes4(0), "unexpected revert selector");
        assertTrue(tester.echidna_accountingFlowsMatch(), "accounting flow predictions disagree with market balances");
        assertTrue(tester.echidna_solvency(), "solvency");
        assertTrue(tester.echidna_positiveIngressRespectsTvlCap(), "positiveIngressRespectsTvlCap");
        assertTrue(tester.echidna_economicCapacityMatchesPositions(), "economicCapacityMatchesPositions");
        assertTrue(tester.echidna_physicalCapacityGeqOi(), "physicalCapacityGeqOi");
        assertTrue(tester.echidna_physicalLedgerMatchesLiveReference(), "physicalLedgerMatchesLiveReference");
        assertTrue(tester.echidna_physicalLedgerMatchesPoolTraversal(), "physicalLedgerMatchesPoolTraversal");
        assertTrue(tester.echidna_marginRatioOrdering(), "marginRatioOrdering");
        assertTrue(tester.echidna_activePositionsHaveOwners(), "activePositionsHaveOwners");
        assertTrue(tester.echidna_activePositionsHavePositiveMargin(), "activePositionsHavePositiveMargin");
        assertTrue(tester.echidna_tickRangeValid(), "tickRangeValid");
        assertTrue(tester.echidna_closedPositionsHaveNoOwner(), "closedPositionsHaveNoOwner");
        assertTrue(tester.echidna_bucketAvailableLeqCapacity(), "bucketAvailableLeqCapacity");
        assertTrue(tester.echidna_claimBookMatchesReserved(), "claimBookMatchesReserved");
        assertTrue(tester.echidna_controllerCoversReserved(), "controllerCoversReserved");
        assertTrue(tester.echidna_opensMatchNextPosId(), "opensMatchNextPosId");
        assertTrue(tester.echidna_releasesBounded(), "releasesBounded");
        assertTrue(tester.echidna_reducesBounded(), "reducesBounded");
        assertTrue(tester.echidna_perpUsdcBoundedByIngress(), "perpUsdcBoundedByIngress");
        assertTrue(tester.echidna_tradingInventoryConserved(), "tradingInventoryConserved");
        assertTrue(tester.echidna_realizedDeficitsReconcile(), "realizedDeficitsReconcile");
        assertTrue(tester.echidna_badDebtExcludesInsurance(), "badDebtExcludesInsurance");
        assertTrue(tester.echidna_nextPosIdNeverDecreases(), "nextPosIdNeverDecreases");
        assertTrue(tester.echidna_oiMatchesPositions(), "oiMatchesPositions");
        assertTrue(tester.echidna_utilizationConserved(), "utilizationConserved");
        assertTrue(
            tester.echidna_zeroCapacityMakersExcludedFromUtilization(),
            "maker with zero eligible capacity earned utilization rewards"
        );
        assertTrue(
            tester.echidna_makerUtilizationMatchesCapacityShare(),
            "maker utilization rewards differ from its capacity share"
        );
        assertTrue(tester.echidna_usdcConserved(), "usdcConserved");
        assertTrue(tester.echidna_claimSurplusCorrect(), "surplus claim changed accounting or paid an incorrect amount");
        assertTrue(tester.echidna_poolPriceWithinSwapBand(), "poolPriceWithinSwapBand");
        assertTrue(tester.echidna_closedPositionsAreEmpty(), "closedPositionsAreEmpty");
        assertTrue(tester.echidna_makerTicksAligned(), "makerTicksAligned");
        assertTrue(tester.echidna_cumulativesNeverDecrease(), "cumulativesNeverDecrease");
        assertTrue(tester.echidna_claimsWellFormed(), "claimsWellFormed");
        assertTrue(tester.echidna_claimTransitionsValid(), "claimTransitionsValid");
        assertTrue(tester.echidna_closedNeverReactivated(), "closedNeverReactivated");
        assertTrue(tester.echidna_fundingConserved(), "fundingConserved");
        assertTrue(tester.echidna_fundingStateMatchesPositions(), "fundingStateMatchesPositions");
        assertTrue(tester.echidna_activeEquityCovered(), "activeEquityCovered");
        assertTrue(tester.echidna_noUnexpectedRevert(), "noUnexpectedRevert");
        assertTrue(tester.echidna_priceImpactBandRespected(), "priceImpactBandRespected");
        assertTrue(tester.echidna_valueWithinBalanceSheet(), "valueWithinBalanceSheet");
    }

    /// @dev Shrunk counterexample: a taker side flip folds the closed position's quote into margin and pays each of
    /// its two swaps' fees separately, against outstanding bad debt.
    function test_takerFlip_BooksFoldedQuoteAndPerSwapFees() public {
        tester.createBadDebtScenario(0, 55_289_653_018_872_461_616_883_905_681_767_734_086_895_616_006_940);
        tester.adjustMaker(3000, -2_200_000, 2256);
        tester.moveIndex(998_307_108);
        (int256 realizedBefore,) = tester.quoteGhosts();
        tester.adjustTaker(604, -1_750_000, -4_000_000, false);
        (int256 realizedAfter,) = tester.quoteGhosts();
        assertTrue(realizedAfter != realizedBefore, "flip did not fold the closed quote");
        assertTrue(tester.echidna_tradingInventoryConserved(), "tradingInventoryConserved");
        assertTrue(tester.echidna_accountingFlowsMatch(), "accountingFlowsMatch");
        assertTrue(tester.echidna_realizedDeficitsReconcile(), "realizedDeficitsReconcile");
        assertTrue(tester.echidna_oiMatchesPositions(), "oiMatchesPositions");
        assertTrue(tester.echidna_fundingStateMatchesPositions(), "fundingStateMatchesPositions");
        assertTrue(tester.echidna_noUnexpectedRevert(), "noUnexpectedRevert");
    }
}
