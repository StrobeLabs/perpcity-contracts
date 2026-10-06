// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {EchidnaTester} from "../../invariant/EchidnaTester.sol";
import {StdAssertions} from "forge-std/StdAssertions.sol";
import {POOL_MANAGER} from "src/libraries/Constants.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";

/// @dev A write-off driven through the handlers, judged by the flow model and the properties.
contract ShortfallFlowTest is EchidnaTester, StdAssertions {
    function test_fullShortLiquidation_WriteOff_KeepsFlowsAndProperties() public {
        uint256 makerId = perp.nextPosId();
        // raw tick indices for 38700..39090, just below the genesis price
        openMaker(0, 1_000e6, 5e8, 5896, 5909, 5);
        openTaker(1, 20e6, -0.2e6);
        uint256 shortId = makerId + 1;
        assertEq(perp.positions(shortId).delta.amount0(), -0.2e6);

        _moveIndexAndAccrue(INITIAL_INDEX * 2, 1 weeks);
        uint256 claim0Before = POOL_MANAGER.balanceOf(address(perp), perp.CURRENCY_0().toId());
        // seed 1 picks the short from [maker, short]
        liquidateTaker(1, 2, 0.2e6);

        assertEq(perp.positionOwner(shortId), address(0));
        uint256 filled = POOL_MANAGER.balanceOf(address(perp), perp.CURRENCY_0().toId()) - claim0Before;
        assertLt(filled, 0.2e6, "remainder written off");
        (, uint160 sqrtPrice,,) = perp.poolState();
        assertEq(sqrtPrice, TickMath.getSqrtPriceAtTick(39090));

        assertFalse(flowMismatch, "flow model");
        assertFalse(unexpectedRevert, "unexpected revert");
        assertTrue(echidna_solvency(), "solvency");
        assertTrue(echidna_physicalCapacityGeqOi(), "physicalCapacityGeqOi");
        assertTrue(echidna_physicalLedgerMatchesLiveReference(), "physicalLedgerMatchesLiveReference");
        assertTrue(echidna_physicalLedgerMatchesPoolTraversal(), "physicalLedgerMatchesPoolTraversal");
        assertTrue(echidna_oiMatchesPositions(), "oiMatchesPositions");
        assertTrue(echidna_fundingStateMatchesPositions(), "fundingStateMatchesPositions");
        assertTrue(echidna_tradingInventoryConserved(), "tradingInventoryConserved");
        assertTrue(echidna_realizedDeficitsReconcile(), "realizedDeficitsReconcile");
        assertTrue(echidna_activeEquityCovered(), "activeEquityCovered");
        assertTrue(echidna_usdcConserved(), "usdcConserved");
        assertTrue(echidna_closedPositionsAreEmpty(), "closedPositionsAreEmpty");
        assertTrue(echidna_priceImpactBandRespected(), "priceImpactBandRespected");
    }
}
