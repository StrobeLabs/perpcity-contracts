// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {PerpProperties} from "./properties/PerpProperties.sol";
import {Test} from "forge-std/Test.sol";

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

    function echidna_capacityGeqOi() public view returns (bool) {
        return property_capacityGeqOi();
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

    function echidna_oiAndCapacityMatchPositions() public view returns (bool) {
        return property_oiAndCapacityMatchPositions();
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

    function unexpectedSelector() public view returns (bytes4) {
        return unexpectedRevertSelector;
    }
}

contract InvariantForgeRunner is Test {
    EchidnaTester internal tester;

    function setUp() public {
        tester = new EchidnaTester();
        bytes4[] memory selectors = new bytes4[](29);
        selectors[0] = bytes4(keccak256("openMaker(uint256,uint128,uint128,int24,int24,uint256)"));
        selectors[1] = bytes4(keccak256("adjustMaker(uint256,int128,int128)"));
        selectors[2] = bytes4(keccak256("liquidateMaker(uint256,uint256,uint128)"));
        selectors[3] = bytes4(keccak256("backstopMaker(uint256,uint256,uint128)"));
        selectors[4] = bytes4(keccak256("openTaker(uint256,uint128,int256)"));
        selectors[5] = bytes4(keccak256("adjustTaker(uint256,int128,int256,bool)"));
        selectors[6] = bytes4(keccak256("liquidateTaker(uint256,uint256,uint128)"));
        selectors[7] = bytes4(keccak256("backstopTaker(uint256,uint256,uint128)"));
        selectors[8] = bytes4(keccak256("donate(uint128)"));
        selectors[9] = bytes4(keccak256("touch()"));
        selectors[10] = bytes4(keccak256("syncProtocolFee()"));
        selectors[11] = bytes4(keccak256("collectCreatorFees(uint256)"));
        selectors[12] = bytes4(keccak256("collectProtocolFees(uint256)"));
        selectors[13] = bytes4(keccak256("setPermissionlessDonationsEnabled(bool)"));
        selectors[14] = bytes4(keccak256("lowerTvlCap(uint256)"));
        selectors[15] = bytes4(keccak256("setTvlCap(uint256)"));
        selectors[16] = bytes4(keccak256("createBadDebtScenario(uint256,uint256)"));
        selectors[17] = bytes4(keccak256("advanceTime(uint256)"));
        selectors[18] = bytes4(keccak256("moveIndex(uint256)"));
        selectors[19] = bytes4(keccak256("release(uint256)"));
        selectors[20] = bytes4(keccak256("pauseReleases()"));
        selectors[21] = bytes4(keccak256("unpauseReleases()"));
        selectors[22] = bytes4(keccak256("pauseClaim(uint256)"));
        selectors[23] = bytes4(keccak256("unpauseClaim(uint256)"));
        selectors[24] = bytes4(keccak256("reduceClaim(uint256,uint256)"));
        selectors[25] = bytes4(keccak256("lowerRateLimit(uint128,uint128)"));
        selectors[26] = bytes4(keccak256("increaseChallengeWindow(uint48)"));
        selectors[27] = bytes4(keccak256("setRateLimit(uint128,uint128)"));
        selectors[28] = bytes4(keccak256("setChallengeWindow(uint48)"));
        targetContract(address(tester));
        targetSelector(FuzzSelector({addr: address(tester), selectors: selectors}));
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 100
    /// forge-config: default.invariant.fail-on-revert = false
    function invariant_echidnaProperties() public view {
        assertEq(tester.unexpectedSelector(), bytes4(0), "unexpected revert selector");
        assertTrue(tester.echidna_noUnexpectedRevert(), "noUnexpectedRevert");
        assertTrue(tester.echidna_solvency(), "solvency");
        assertTrue(tester.echidna_accountedTvlWithinCap(), "accountedTvlWithinCap");
        assertTrue(tester.echidna_capacityGeqOi(), "capacityGeqOi");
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
        assertTrue(tester.echidna_oiAndCapacityMatchPositions(), "oiAndCapacityMatchPositions");
        assertTrue(tester.echidna_usdcConserved(), "usdcConserved");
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
        assertTrue(tester.echidna_priceImpactBandRespected(), "priceImpactBandRespected");
        assertTrue(tester.echidna_valueWithinBalanceSheet(), "valueWithinBalanceSheet");
    }
}
