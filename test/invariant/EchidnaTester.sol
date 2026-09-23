// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {PerpProperties} from "./properties/PerpProperties.sol";

contract EchidnaTester is PerpProperties {
    constructor() {
        setup();
    }

    function echidna_solvency() public view returns (bool) {
        return property_solvency();
    }

    function echidna_accountedTvlWithinCap() public view returns (bool) {
        return property_accountedTvlWithinCap();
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

    function echidna_usdcConserved() public view returns (bool) {
        return property_usdcConserved();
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
}
