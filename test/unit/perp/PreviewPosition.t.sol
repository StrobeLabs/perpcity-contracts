// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { SafeCastLib } from "solady/src/utils/SafeCastLib.sol";
import { Q96 } from "src/libraries/Constants.sol";
import { Position, PositionPreview } from "src/libraries/Structs.sol";

import { PreviewValuationBase } from "../../utils/PreviewValuationBase.sol";
import { TakerActionExpected } from "../../utils/TakerActionExpected.sol";

contract PreviewPositionTest is PreviewValuationBase {
    using SafeCastLib for *;

    function setUp() public override {
        super.setUp();
        openMaker1();
        openMaker2();
        openTaker1();
        openTaker2();
    }

    // Reverts

    function test_previewPosition_Reverts_PositionDoesNotExist() public {
        expectRevert_PositionDoesNotExist(users.attacker, abi.encodeCall(perp.previewPosition, (posIds.taker2 + 1)));
    }

    // Happy paths

    /// @dev The liquidatable flag mirrors liquidateTaker's eligibility gate.
    function test_previewPosition_LiquidatableAgreesWithLiquidateTaker() public {
        assertFalse(perp.previewPosition(posIds.taker1).liquidatable);
        moveIndexAndSettle(perp, INITIAL_INDEX / 2, 1 days);
        PositionPreview memory pv = perp.previewPosition(posIds.taker1);
        assertTrue(pv.liquidatable);
        assertTrue(pv.backstoppable);
        assertLt(pv.equity, 0);
        assertFalse(pv.meetsInitialMargin);
    }

    function test_previewPosition_TakerMatchesSettlement() public {
        _accrueSomeTime();
        PositionPreview memory longPreview = perp.previewPosition(posIds.taker1);
        PositionPreview memory shortPreview = perp.previewPosition(posIds.taker2);
        perp.touch();
        _assertTakerPreview(posIds.taker1, users.taker1, longPreview);
        _assertTakerPreview(posIds.taker2, users.taker2, shortPreview);
    }

    /// @dev Maker previews settle LP fees, funding, and utilization earnings identically to adjustMaker.
    function test_previewPosition_MakerMatchesSettlement() public {
        _accrueSomeTime();

        PositionPreview memory pv = perp.previewPosition(posIds.maker1);
        assertTrue(pv.isMaker);
        assertGt(pv.pendingLpFees, 0, "lp fees from taker volume");

        vm.prank(users.maker1);
        perp.adjustMaker(makerMarginParams(posIds.maker1, 0));

        Position memory pos = perp.positions(posIds.maker1);
        assertGe(pv.settledMargin, 0);
        assertEq(uint256(pos.margin), pv.settledMargin.toUint256(), "preview matches settled margin");

        // component conservation: settledMargin = stored margin + lp fees + util earnings - funding
        int256 reconstructed =
            pv.settledMargin - pv.pendingLpFees.toInt256() - pv.pendingUtil.toInt256() + pv.pendingFunding;
        assertEq(reconstructed.toUint256(), uint256(MAKER_1_MARGIN), "components reconcile to the raw stored margin");
    }

    function test_previewPosition_PayableLiqFeeIsCappedAtEquity() public {
        PositionPreview memory healthy = perp.previewPosition(posIds.taker1);
        assertGt(healthy.nominalLiqFee, 0);
        assertEq(healthy.payableLiqFee, healthy.nominalLiqFee, "healthy: payable == nominal");
        assertFalse(healthy.liquidatable);

        moveIndexAndSettle(perp, INITIAL_INDEX / 2, 1 days);
        PositionPreview memory underwater = perp.previewPosition(posIds.taker1);
        assertTrue(underwater.liquidatable);
        assertLt(underwater.equity, 0);
        assertGt(underwater.nominalLiqFee, 0);
        assertEq(underwater.payableLiqFee, 0, "underwater: payable is 0");
    }

    function test_previewPosition_ResidualShortValuedAtPerpDebt() public {
        createValuationPerp();
        int24 tickUpper = 39_600;
        uint256 posId = openMaker(makerParams(users.maker1, VALUATION_MAKER_MARGIN, 39_300, tickUpper, 300e6));
        for (uint256 i; i < 6; ++i) {
            openValuationTaker(3e6);
        }
        vm.warp(block.timestamp + 2 hours);
        perp.touch();
        (int24 tick,,,) = perp.poolState();
        assertGe(tick, tickUpper, "price passed through the range");
        // Price above the range: the range holds only USD, so net exposure equals the perp debt.
        (uint256 netNotional, uint256 liquidityValue) = assertValuationBounds(posId);
        assertGt(netNotional, liquidityValue, "perp debt dominates the USD inventory");
        assertEq(perp.previewPosition(posId).value, netNotional);
    }

    function test_previewPosition_NetLongValuedAtInventoryNotional() public {
        createValuationPerp();
        int24 tickLower = 38_400;
        uint256 posId = openMaker(makerParams(users.maker1, VALUATION_MAKER_MARGIN, tickLower, 38_700, 300e6));
        for (uint256 i; i < 6; ++i) {
            openValuationTaker(-3e6);
        }
        (int24 tick,,,) = perp.poolState();
        assertLt(tick, tickLower, "price fell through the range");
        (uint256 netNotional, uint256 liquidityValue) = assertValuationBounds(posId);
        assertEq(netNotional, liquidityValue);
        assertEq(perp.previewPosition(posId).value, netNotional);
    }

    // Helpers

    function _accrueSomeTime() internal {
        updateBeacon(INITIAL_INDEX * 21 / 20);
        perp.touch();
        skip(1 hours);
        perp.touch();
        skip(1 days);
    }

    function _assertTakerPreview(uint256 id, address holder, PositionPreview memory pv) internal {
        Position memory beforePos = perp.positions(id);
        (int256 funding, uint256 util, uint256 reserve) =
            TakerActionExpected.settlement(beforePos, perp.takerDetails(id), perp.cumulatives());
        assertFalse(pv.isMaker);
        assertNotEq(funding, 0, "nonzero raw-balance funding");
        assertGt(util, 0, "elapsed utilization");
        assertEq(pv.pendingFunding, funding);
        assertEq(pv.pendingUtil, util);
        assertEq(pv.pendingReserveUtil, reserve);
        assertEq(pv.settledMargin, int256(uint256(beforePos.margin)) - funding - int256(util));
        assertEq(
            pv.value,
            uint256(
                    beforePos.delta.amount0() < 0
                        ? -int256(beforePos.delta.amount0())
                        : int256(beforePos.delta.amount0())
                ) * pv.markPrice / Q96
        );
        assertEq(
            pv.unrealizedPnl,
            int256(beforePos.delta.amount0()) * int256(pv.markPrice) / int256(Q96) + beforePos.delta.amount1()
        );
        assertEq(pv.equity, pv.settledMargin + pv.unrealizedPnl);
        vm.prank(holder);
        perp.adjustTaker(takerMarginParams(id, 0));
        assertEq(int256(uint256(perp.positions(id).margin)), pv.settledMargin);
    }
}
