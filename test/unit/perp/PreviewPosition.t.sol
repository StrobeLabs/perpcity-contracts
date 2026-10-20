// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {MakerValuationTestBase} from "../../utils/MakerValuationTestBase.sol";
import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import "src/libraries/Structs.sol";
import {SafeCastLib} from "solady/src/utils/SafeCastLib.sol";
import {FixedPointMathLib} from "solady/src/utils/FixedPointMathLib.sol";

contract PreviewPositionTest is MakerValuationTestBase {
    using SafeTransferLib for address;
    using SafeCastLib for *;
    using FixedPointMathLib for *;

    function setUp() public override {
        super.setUp();
        openMaker1();
        openMaker2();
        openTaker1();
        openTaker2();
    }

    function _accrueSomeTime() internal {
        updateBeacon(INITIAL_INDEX * 21 / 20);
        perp.touch();
        skip(1 hours);
        perp.touch();
        skip(1 days);
    }

    function test_previewPosition_Reverts_PositionDoesNotExist() public {
        expectRevert_PositionDoesNotExist(address(this), abi.encodeCall(perp.previewPosition, (posIds.taker2 + 1)));
    }

    /// @dev The preview's settled margin must equal what a same-block no-op settlement writes.
    function test_previewPosition_TakerMatchesSettlement() public {
        _accrueSomeTime();

        PositionPreview memory pv = perp.previewPosition(posIds.taker1);
        assertFalse(pv.isMaker);
        assertGt(pv.pendingUtil, 0, "utilization accrued over the idle window");

        vm.prank(users.taker1);
        perp.adjustTaker(takerMarginParams(posIds.taker1, 0));

        Position memory pos = position(perp, posIds.taker1);
        assertGe(pv.settledMargin, 0);
        assertEq(uint256(pos.margin), pv.settledMargin.toUint256(), "preview matches settled margin");
    }

    /// @dev Maker previews settle LP fees, funding, and utilization earnings identically to adjustMaker.
    function test_previewPosition_MakerMatchesSettlement() public {
        _accrueSomeTime();

        PositionPreview memory pv = perp.previewPosition(posIds.maker1);
        assertTrue(pv.isMaker);
        assertGt(pv.pendingLpFees, 0, "lp fees from taker volume");

        vm.prank(users.maker1);
        perp.adjustMaker(makerMarginParams(posIds.maker1, 0));

        Position memory pos = position(perp, posIds.maker1);
        assertGe(pv.settledMargin, 0);
        assertEq(uint256(pos.margin), pv.settledMargin.toUint256(), "preview matches settled margin");

        // component conservation: settledMargin = stored margin + lp fees + util earnings - funding
        int256 reconstructed =
            pv.settledMargin - pv.pendingLpFees.toInt256() - pv.pendingUtil.toInt256() + pv.pendingFunding;
        assertEq(reconstructed.toUint256(), uint256(MAKER_1_MARGIN), "components reconcile to the raw stored margin");
    }

    /// @dev The liquidatable flag mirrors liquidateTaker's eligibility gate.
    function test_previewPosition_LiquidatableAgreesWithLiquidateTaker() public {
        // healthy: preview says not liquidatable and liquidation reverts
        PositionPreview memory pv = perp.previewPosition(posIds.taker1);
        assertFalse(pv.liquidatable);
        uint128 perpAmount = fullTakerAmount(posIds.taker1);
        vm.expectRevert(Errors.NotLiquidatable.selector);
        vm.prank(users.liquidator);
        perp.liquidateTaker(posIds.taker1, users.liquidationFeeRecipient, perpAmount);

        // crash: preview says liquidatable and liquidation succeeds
        updateBeacon(INITIAL_INDEX * 1 / 2);
        perp.touch();
        skip(1 hours);
        perp.touch();
        skip(1 days);

        pv = perp.previewPosition(posIds.taker1);
        assertTrue(pv.liquidatable);
        assertTrue(pv.backstoppable, "underwater position is below the backstop threshold too");
        assertLt(pv.equity, 0, "deeply underwater in this scenario");
        assertFalse(pv.meetsInitialMargin);

        perpAmount = fullTakerAmount(posIds.taker1);
        vm.prank(users.liquidator);
        perp.liquidateTaker(posIds.taker1, users.liquidationFeeRecipient, perpAmount);
    }

    /// @dev Preview must not mutate state: cumulatives, rates, and stored positions are untouched.
    function test_previewPosition_IsReadOnly() public {
        _accrueSomeTime();

        Cumulatives memory cumlsBefore = perp.cumulatives();
        Rates memory ratesBefore = perp.rates();
        Position memory posBefore = position(perp, posIds.maker1);

        PositionPreview memory first = perp.previewPosition(posIds.maker1);
        PositionPreview memory second = perp.previewPosition(posIds.maker1);

        assertEq(first.settledMargin, second.settledMargin);
        assertEq(first.equity, second.equity);

        Cumulatives memory cumlsAfter = perp.cumulatives();
        assertEq(cumlsBefore.fundingX96, cumlsAfter.fundingX96);
        assertEq(cumlsBefore.longUtilPaymentsX96, cumlsAfter.longUtilPaymentsX96);
        assertEq(perp.rates().lastTouch, ratesBefore.lastTouch);
        assertEq(position(perp, posIds.maker1).margin, posBefore.margin);
    }

    function test_previewPosition_PayableLiqFeeIsCappedAtEquity() public {
        PositionPreview memory healthy = perp.previewPosition(posIds.taker1);
        assertGt(healthy.nominalLiqFee, 0);
        assertEq(healthy.payableLiqFee, healthy.nominalLiqFee, "healthy: payable == nominal");
        assertFalse(healthy.liquidatable);

        updateBeacon(INITIAL_INDEX * 1 / 2);
        perp.touch();
        skip(1 hours);
        perp.touch();
        skip(1 days);

        PositionPreview memory underwater = perp.previewPosition(posIds.taker1);
        assertTrue(underwater.liquidatable);
        assertLt(underwater.equity, 0);
        assertGt(underwater.nominalLiqFee, 0);
        assertEq(underwater.payableLiqFee, 0, "underwater: payable is 0");
    }

    function test_previewPosition_ResidualShortValuedAtPerpDebt() public {
        createValuationMarket();
        uint256 posId = openValuationMaker(39300, 39600, 300e6, 50_000e6);
        for (uint256 i; i < 6; ++i) {
            openValuationTaker(3e6);
        }
        vm.warp(block.timestamp + 2 hours);
        perp.touch();
        (int24 tick,,,) = perp.poolState();
        assertGe(tick, 39600, "price passed through the range");
        // Price above the range: the range holds only USD, so net exposure equals the perp debt.
        (uint256 netNotional, uint256 liquidityValue) = assertValuationBounds(posId);
        assertGt(netNotional, liquidityValue, "perp debt dominates the USD inventory");
        assertEq(perp.previewPosition(posId).value, netNotional);
    }

    function test_previewPosition_NetLongValuedAtInventoryNotional() public {
        createValuationMarket();
        uint256 posId = openValuationMaker(38400, 38700, 300e6, 50_000e6);
        for (uint256 i; i < 6; ++i) {
            openValuationTaker(-3e6);
        }
        (int24 tick,,,) = perp.poolState();
        assertLt(tick, 38400, "price fell through the range");
        (uint256 netNotional, uint256 liquidityValue) = assertValuationBounds(posId);
        assertEq(netNotional, liquidityValue);
        assertEq(perp.previewPosition(posId).value, netNotional);
    }
}
