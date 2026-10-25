// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { BalanceDelta, toBalanceDelta } from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady/src/utils/SafeCastLib.sol";
import { SafeTransferLib } from "solady/src/utils/SafeTransferLib.sol";
import { IPerp } from "src/interfaces/IPerp.sol";
import { IWithdrawalController } from "src/interfaces/IWithdrawalController.sol";
import { WithdrawalController } from "src/WithdrawalController.sol";
import { E6, INT_Q96, MAX_INDEX_X96, Q96, USDC } from "src/libraries/Constants.sol";
import { Errors } from "src/libraries/Errors.sol";
import { PerpFundingLogic } from "src/libraries/PerpFundingLogic.sol";
import { PerpLogic } from "src/libraries/PerpLogic.sol";
import {
    Cumulatives,
    FeeFund,
    FundingState,
    Maker,
    MakerFunding,
    Modules,
    OpenInterest,
    PhysicalCapacity,
    Position,
    PositionPreview,
    SolvencyState,
    Taker,
    TickInfo
} from "src/libraries/Structs.sol";
import { Perp } from "src/Perp.sol";
import { Base } from "./../../Base.sol";
import { FlatFees } from "./../../mocks/Fees.sol";
import { SettableFunding } from "./../../mocks/Funding.sol";
import { FlatMarginRatios, SettableMarginRatios } from "./../../mocks/MarginRatios.sol";
import { PerpMock } from "./../../mocks/PerpMock.sol";

contract LiquidateMakerTest is Base {
    using SafeCastLib for *;
    using SafeTransferLib for address;
    using FixedPointMathLib for *;

    modifier whenLiquidatableMaker() {
        openTaker1();
        moveIndexAndSettle(perp, INITIAL_INDEX * 3 / 2, 1 weeks);
        assertTrue(perp.previewPosition(posIds.maker1).liquidatable, "fixture must pass eligibility");
        _;
    }

    struct ConversionCap {
        uint256 fee;
        uint256 buffer;
    }

    /// @dev Each fee multiplication floors independently, allowing at most one fee atom of drift per call.
    uint256 internal constant FEE_ROUNDING_TOLERANCE_PER_CALL = 1;

    /// @dev V4 floors each removal's amounts, so residual, reserve and fee bases drift a few atoms per step.
    uint256 internal constant SPLIT_DUST_TOLERANCE = 16;

    function setUp() public override {
        super.setUp();
        upgradeToPerpMock(perp);
        openMaker1();
        openMaker2();
    }

    // Reverts

    // Valid-position leaves precede amount validation, eligibility and the partial/full-removal split.
    function test_liquidateMaker_Reverts_PositionDoesNotExist() public {
        expectRevert_PositionDoesNotExist(
            users.liquidator, abi.encodeCall(perp.liquidateMaker, (posIds.maker2 + 1, users.liquidationFeeRecipient, 1))
        );
    }

    function test_liquidateMaker_Reverts_NonMakerPosition() public {
        openTaker1();

        expectRevert_NonMakerPosition(
            users.liquidator, abi.encodeCall(perp.liquidateMaker, (posIds.taker1, users.liquidationFeeRecipient, 1))
        );
    }

    function test_liquidateMaker_Reverts_NotLiquidatable_AtLiquidationThreshold() public {
        (Perp targetPerp, uint256 posId) = _makerAtLiquidationThreshold(false);
        uint128 liquidityAmount = _fullMakerLiquidity(targetPerp, posId);
        vm.expectRevert(Errors.NotLiquidatable.selector);
        vm.prank(users.liquidator);
        targetPerp.liquidateMaker(posId, users.liquidationFeeRecipient, liquidityAmount);
    }

    function test_liquidateMaker_Reverts_ZeroLiquidity() public {
        vm.expectRevert(Errors.ZeroLiquidity.selector);
        vm.prank(users.liquidator);
        perp.liquidateMaker(posIds.maker1, users.liquidationFeeRecipient, 0);
    }

    function test_liquidateMaker_Reverts_MaxAmtExceeded() public {
        uint128 liquidityAmount = _fullMakerLiquidity(posIds.maker1) + 1;
        vm.expectRevert(Errors.MaxAmtExceeded.selector);
        vm.prank(users.liquidator);
        perp.liquidateMaker(posIds.maker1, users.liquidationFeeRecipient, liquidityAmount);
    }

    function test_liquidateMaker_Reverts_NegativeMargin() public {
        uint128 longCap = perp.capacity().long;
        openTaker(takerParams(users.taker1, TAKER_1_MARGIN, longCap.toInt256() * 3 / 5));

        moveIndexAndSettle(perp, INITIAL_INDEX * 3 / 2, 2 weeks);

        uint128 liquidityAmount = _fullMakerLiquidity(posIds.maker1) / 100;
        vm.expectRevert(Errors.NegativeMargin.selector);
        vm.prank(users.liquidator);
        perp.liquidateMaker(posIds.maker1, users.liquidationFeeRecipient, liquidityAmount);
    }

    function test_liquidateMaker_Reverts_HealthNotImproved_Partial() public {
        Perp highFeePerp = createPerpWithLiqFee(2e6);
        uint256 posId = openMaker(highFeePerp, maker1Params());
        uint128 liquidityAmount = _fullMakerLiquidity(highFeePerp, posId) / 2;

        vm.expectRevert(Errors.HealthNotImproved.selector);
        vm.prank(users.liquidator);
        highFeePerp.liquidateMaker(posId, users.liquidationFeeRecipient, liquidityAmount);
    }

    function test_liquidateMaker_Reverts_ShortCloseCapacityExceeded_Conversion() public {
        uint128 longCap = perp.capacity().long;
        openTaker(takerParams(users.taker1, TAKER_1_MARGIN, longCap.toInt256() * 3 / 5));

        moveIndexAndSettle(perp, INITIAL_INDEX * 3 / 2, 2 weeks);

        uint128 liquidityAmount = _fullMakerLiquidity(posIds.maker1);

        vm.expectRevert(Errors.ShortCloseCapacityExceeded.selector);
        vm.prank(users.liquidator);
        perp.liquidateMaker(posIds.maker1, users.liquidationFeeRecipient, liquidityAmount);
    }

    // Happy paths

    function test_liquidateMaker_OneHealthUnitBelowLiquidationThreshold() public {
        (Perp targetPerp, uint256 posId) = _makerAtLiquidationThreshold(true);
        uint128 liquidityAmount = _fullMakerLiquidity(targetPerp, posId);
        vm.prank(users.liquidator);
        targetPerp.liquidateMaker(posId, users.liquidationFeeRecipient, liquidityAmount);
        assertEq(targetPerp.positionOwner(posId), address(0));
    }

    // Full removal either converts a residual perp leg or closes a flat position.
    function test_liquidateMaker_ConvertsToTaker() public whenLiquidatableMaker {
        PositionPreview memory preview = perp.previewPosition(posIds.maker1);
        Maker memory maker = perp.makerDetails(posIds.maker1);
        BalanceDelta removed = _removedPrincipal(perp, maker, maker.liquidity);
        BalanceDelta expectedDelta = perp.positions(posIds.maker1).delta + removed;
        uint128 expectedMargin = (preview.settledMargin - preview.payableLiqFee.toInt256()).toUint256().toUint128();
        Cumulatives memory cumls = perp.cumulatives();
        FundingState memory fundingBefore = perp.fundingState();
        PhysicalCapacity memory physicalBefore = PerpMock(address(perp)).rawPhysicalCapacity();
        FeeFund memory feeFundBefore = perp.feeFund();
        OpenInterest memory expectedOi = perp.openInterest();
        assertLt(expectedDelta.amount0(), 0, "fixture leaves a short residual");
        expectedOi.short += uint128(expectedDelta.amount0().abs());
        uint128 totalMarginBefore = perp.solvencyState().totalMargin;
        uint256 perpBefore = USDC.balanceOf(address(perp));
        uint256 recipientBefore = USDC.balanceOf(users.liquidationFeeRecipient);
        uint256 liquidatorBefore = USDC.balanceOf(users.liquidator);
        uint256 ownerBefore = USDC.balanceOf(users.maker1);
        uint256 nextId = perp.nextPosId();

        vm.expectEmit(address(perp));
        emit IPerp.PhysicalCapacityUpdated(_removalPhysical(perp, maker, maker.liquidity));
        vm.expectEmit(address(perp));
        emit IPerp.OpenInterestUpdated(expectedOi);
        vm.expectEmit(address(perp));
        emit IPerp.MakerConverted(
            posIds.maker1,
            users.maker1,
            0,
            0,
            preview.pendingFunding,
            preview.pendingLpFees,
            expectedDelta,
            expectedMargin,
            0,
            cumls.fundingX96,
            MakerFunding(0, 0)
        );
        vm.expectEmit(address(perp));
        emit IPerp.MakerLiquidated(posIds.maker1, users.liquidationFeeRecipient, maker.liquidity, preview.payableLiqFee);
        vm.expectEmit(address(perp));
        emit IPerp.MarginTransferred(
            -preview.payableLiqFee.toInt256().toInt128(),
            totalMarginBefore - uint128(preview.payableLiqFee)
        );
        expectNoOwnerUpdate(perp);
        vm.prank(users.liquidator);
        perp.liquidateMaker(posIds.maker1, users.liquidationFeeRecipient, maker.liquidity);

        assertEq(
            abi.encode(perp.positions(posIds.maker1)),
            abi.encode(Position(expectedDelta, expectedMargin, cumls.fundingX96))
        );
        Maker memory emptyMaker;
        assertEq(abi.encode(perp.makerDetails(posIds.maker1)), abi.encode(emptyMaker));
        assertEq(
            abi.encode(perp.takerDetails(posIds.maker1)),
            abi.encode(Taker(cumls.shortUtilPaymentsX96, cumls.shortReserveUtilPaymentsX96))
        );
        assertEq(abi.encode(perp.openInterest()), abi.encode(expectedOi));
        _assertRemovalLedgers(perp, maker, maker.liquidity, removed, fundingBefore, physicalBefore);
        assertEq(abi.encode(perp.feeFund()), abi.encode(feeFundBefore));
        assertEq(perp.solvencyState().badDebt, 0);
        assertEq(perp.solvencyState().totalMargin, totalMarginBefore - preview.payableLiqFee);
        assertEq(USDC.balanceOf(address(perp)), perpBefore - preview.payableLiqFee);
        assertEq(USDC.balanceOf(users.liquidationFeeRecipient), recipientBefore + preview.payableLiqFee);
        assertEq(USDC.balanceOf(users.liquidator), liquidatorBefore);
        assertEq(USDC.balanceOf(users.maker1), ownerBefore);
        assertEq(perp.positionOwner(posIds.maker1), users.maker1);
        assertEq(perp.nextPosId(), nextId);
    }

    function test_liquidateMaker_Conversion_FoldsNegativeMarginIntoQuote() public whenLiquidatableMaker {
        for (uint256 i; i < 120 && perp.previewPosition(posIds.maker1).settledMargin >= 0; ++i) {
            skip(1 days);
            perp.touch();
        }
        PositionPreview memory beforePv = perp.previewPosition(posIds.maker1);
        assertLt(beforePv.settledMargin, 0, "conversion must take the negative-cash branch");
        assertEq(beforePv.payableLiqFee, 0);
        Position memory beforePos = perp.positions(posIds.maker1);
        Maker memory maker = perp.makerDetails(posIds.maker1);
        (, uint160 sqrtPrice,,) = perp.poolState();
        (uint256 removedPerps, uint256 removedUsd) =
            principalAmounts(maker.tickLower, maker.tickUpper, maker.liquidity, sqrtPrice, false);
        uint128 debtBefore = perp.solvencyState().badDebt;
        uint80 insuranceBefore = perp.feeFund().insurance;
        uint256 recipientBefore = USDC.balanceOf(users.liquidationFeeRecipient);
        uint256 perpBefore = USDC.balanceOf(address(perp));
        uint128 totalMarginBefore = perp.solvencyState().totalMargin;
        OpenInterest memory beforeOi = perp.openInterest();
        Cumulatives memory cumls = perp.cumulatives();
        BalanceDelta expectedDelta = toBalanceDelta(
            (int256(beforePos.delta.amount0()) + removedPerps.toInt256()).toInt128(),
            (int256(beforePos.delta.amount1()) + removedUsd.toInt256() + beforePv.settledMargin).toInt128()
        );
        vm.expectEmit(address(perp));
        emit IPerp.MakerConverted(
            posIds.maker1,
            users.maker1,
            0,
            0,
            beforePv.pendingFunding,
            beforePv.pendingLpFees,
            expectedDelta,
            0,
            0,
            cumls.fundingX96,
            MakerFunding(0, 0)
        );
        vm.expectEmit(address(perp));
        emit IPerp.MakerLiquidated(posIds.maker1, users.liquidationFeeRecipient, maker.liquidity, 0);
        vm.prank(users.liquidator);
        perp.liquidateMaker(posIds.maker1, users.liquidationFeeRecipient, maker.liquidity);

        Position memory converted = perp.positions(posIds.maker1);
        assertEq(converted.margin, 0);
        assertEq(int256(converted.delta.amount0()), int256(beforePos.delta.amount0()) + removedPerps.toInt256());
        assertEq(
            int256(converted.delta.amount1()),
            int256(beforePos.delta.amount1()) + removedUsd.toInt256() + beforePv.settledMargin,
            "negative cash is preserved as quote debt"
        );
        assertEq(perp.makerDetails(posIds.maker1).liquidity, 0);
        assertEq(perp.positionOwner(posIds.maker1), users.maker1);
        assertEq(perp.solvencyState().badDebt, debtBefore, "conversion must defer debt recognition to the taker close");
        assertEq(perp.feeFund().insurance, insuranceBefore);
        assertEq(USDC.balanceOf(users.liquidationFeeRecipient), recipientBefore);
        assertEq(USDC.balanceOf(address(perp)), perpBefore);
        assertEq(perp.solvencyState().totalMargin, totalMarginBefore);
        assertEq(converted.lastCumlFundingX96, cumls.fundingX96);
        assertEq(perp.openInterest().long, beforeOi.long);
        assertEq(perp.openInterest().short, beforeOi.short + expectedDelta.amount0().abs());
        assertEq(
            abi.encode(perp.takerDetails(posIds.maker1)),
            abi.encode(Taker(cumls.shortUtilPaymentsX96, cumls.shortReserveUtilPaymentsX96))
        );
    }

    function test_liquidateMaker_Conversion_RegistersLongResidualAndCheckpoints() public {
        _openLongResidualLiquidatableMaker();
        PositionPreview memory preview = perp.previewPosition(posIds.maker1);
        Maker memory maker = perp.makerDetails(posIds.maker1);
        BalanceDelta expectedDelta =
            perp.positions(posIds.maker1).delta + _removedPrincipal(perp, maker, maker.liquidity);
        uint128 expectedMargin = (preview.settledMargin - preview.payableLiqFee.toInt256()).toUint256().toUint128();
        Cumulatives memory cumls = perp.cumulatives();
        OpenInterest memory expectedOi = perp.openInterest();
        assertGt(expectedDelta.amount0(), 0, "fixture must leave a long residual");
        expectedOi.long += uint128(expectedDelta.amount0());

        vm.expectEmit(address(perp));
        emit IPerp.OpenInterestUpdated(expectedOi);
        vm.expectEmit(address(perp));
        emit IPerp.MakerConverted(
            posIds.maker1,
            users.maker1,
            0,
            0,
            preview.pendingFunding,
            preview.pendingLpFees,
            expectedDelta,
            expectedMargin,
            0,
            cumls.fundingX96,
            MakerFunding(0, 0)
        );
        vm.prank(users.liquidator);
        perp.liquidateMaker(posIds.maker1, users.liquidationFeeRecipient, maker.liquidity);

        assertEq(
            abi.encode(perp.positions(posIds.maker1)),
            abi.encode(Position(expectedDelta, expectedMargin, cumls.fundingX96))
        );
        assertEq(abi.encode(perp.openInterest()), abi.encode(expectedOi));
        Maker memory emptyMaker;
        assertEq(abi.encode(perp.makerDetails(posIds.maker1)), abi.encode(emptyMaker));
        assertEq(perp.positionOwner(posIds.maker1), users.maker1);
        assertEq(
            abi.encode(perp.takerDetails(posIds.maker1)),
            abi.encode(Taker(cumls.longUtilPaymentsX96, cumls.longReserveUtilPaymentsX96))
        );
    }

    // Partial removal preserves maker identity and must leave nonnegative margin with strictly better health.
    function test_liquidateMaker_Partial() public whenLiquidatableMaker {
        PositionPreview memory preview = perp.previewPosition(posIds.maker1);
        Position memory beforePos = perp.positions(posIds.maker1);
        Maker memory beforeMaker = perp.makerDetails(posIds.maker1);
        uint128 removedLiquidity = beforeMaker.liquidity / 10;
        BalanceDelta removed = _removedPrincipal(perp, beforeMaker, removedLiquidity);
        BalanceDelta expectedDelta = beforePos.delta + removed;
        uint256 fee = PerpLogic.makerMarkLiqFeeBase(
                beforePos.delta,
                TickMath.getSqrtPriceAtTick(beforeMaker.tickLower),
                TickMath.getSqrtPriceAtTick(beforeMaker.tickUpper),
                beforeMaker.liquidity,
                removedLiquidity,
                preview.markPrice
            ).fullMulDiv(fees.liqFee(), E6);
        assertLt(fee, preview.payableLiqFee, "partial nominal fee is below the full-removal cap");
        uint128 expectedMargin = (preview.settledMargin - fee.toInt256()).toUint256().toUint128();
        Cumulatives memory cumls = perp.cumulatives();
        (int24 tick,,,) = perp.poolState();
        (MakerFunding memory checkpoint, uint256 lpCheckpoint) =
            PerpMock(address(perp)).makerCheckpoints(beforeMaker.tickLower, beforeMaker.tickUpper, tick);
        FundingState memory fundingBefore = perp.fundingState();
        PhysicalCapacity memory physicalBefore = PerpMock(address(perp)).rawPhysicalCapacity();
        OpenInterest memory oiBefore = perp.openInterest();
        uint128 totalMarginBefore = perp.solvencyState().totalMargin;
        uint256 perpBefore = USDC.balanceOf(address(perp));
        uint256 recipientBefore = USDC.balanceOf(users.liquidationFeeRecipient);
        uint256 ownerBefore = USDC.balanceOf(users.maker1);
        uint256 liquidatorBefore = USDC.balanceOf(users.liquidator);
        uint256 nextId = perp.nextPosId();

        vm.expectEmit(address(perp));
        emit IPerp.PhysicalCapacityUpdated(_removalPhysical(perp, beforeMaker, removedLiquidity));
        vm.expectEmit(address(perp));
        emit IPerp.MakerAdjusted(
            posIds.maker1,
            users.maker1,
            0,
            0,
            preview.pendingFunding,
            preview.pendingLpFees,
            expectedDelta,
            expectedMargin,
            beforeMaker.liquidity - removedLiquidity,
            cumls.fundingX96,
            checkpoint
        );
        vm.expectEmit(address(perp));
        emit IPerp.MakerLiquidated(posIds.maker1, users.liquidationFeeRecipient, removedLiquidity, fee);
        vm.expectEmit(address(perp));
        emit IPerp.MarginTransferred(-fee.toInt256().toInt128(), totalMarginBefore - uint128(fee));
        expectNoOwnerUpdate(perp);
        vm.prank(users.liquidator);
        perp.liquidateMaker(posIds.maker1, users.liquidationFeeRecipient, removedLiquidity);

        Maker memory expectedMaker = beforeMaker;
        expectedMaker.liquidity -= removedLiquidity;
        expectedMaker.lastCumlFunding = checkpoint;
        expectedMaker.lastFundingCorrectionX128 = cumls.fundingCorrectionX128;
        expectedMaker.lastLpFeeGrowthInsideX128 = lpCheckpoint;
        assertEq(
            abi.encode(perp.positions(posIds.maker1)),
            abi.encode(Position(expectedDelta, expectedMargin, cumls.fundingX96))
        );
        assertEq(abi.encode(perp.makerDetails(posIds.maker1)), abi.encode(expectedMaker));
        assertEq(abi.encode(perp.takerDetails(posIds.maker1)), abi.encode(Taker(0, 0)));
        assertEq(abi.encode(perp.openInterest()), abi.encode(oiBefore));
        _assertRemovalLedgers(perp, beforeMaker, removedLiquidity, removed, fundingBefore, physicalBefore);
        assertEq(perp.solvencyState().totalMargin, totalMarginBefore - fee);
        assertEq(USDC.balanceOf(address(perp)), perpBefore - fee);
        assertEq(USDC.balanceOf(users.liquidationFeeRecipient), recipientBefore + fee);
        assertEq(USDC.balanceOf(users.maker1), ownerBefore);
        assertEq(USDC.balanceOf(users.liquidator), liquidatorBefore);
        assertEq(perp.positionOwner(posIds.maker1), users.maker1);
        assertEq(perp.nextPosId(), nextId);
    }

    function test_liquidateMaker_Conversion_CapsFeeAboveResidualBuffer() public {
        SettableMarginRatios capRatios = new SettableMarginRatios();
        vm.label(address(capRatios), "SettableMarginRatios");
        capRatios.setTakerMarginRatios(TAKER_INIT_RATIO, 0.07e6, 0.04e6);
        Modules memory m = modules;
        m.fees = new FlatFees(C_FEE, INS_FEE, LP_FEE, 0.01e18, 0.01e18, 1e6);
        vm.label(address(m.fees), "HighLiqFees");
        m.marginRatios = capRatios;
        Perp highLiqFeePerp = createPerp(m);

        uint256 highLiqFeeMakerPosId = openMaker(highLiqFeePerp, maker1Params());
        openMaker(highLiqFeePerp, maker2Params());
        openTaker(highLiqFeePerp, taker1Params());

        // Keep the mark inside maker 1's range so the mark-based fee base is the in-range inventory, not zero.
        updateBeacon(INITIAL_INDEX * 103 / 100);
        highLiqFeePerp.touch();

        PositionPreview memory tip = highLiqFeePerp.previewPosition(highLiqFeeMakerPosId);
        assertGt(tip.nominalLiqFee, 0, "in-range mark yields a positive mark-based fee");
        (, uint256 reserveTip) = _residualAfterFullRemoval(highLiqFeePerp, highLiqFeeMakerPosId, tip.markPrice);
        // Sit just above the residual buffer so the 100% mark-based nominal still exceeds feeCapEquity and the
        // cap binds. Init is lowered only for the withdraw, then restored.
        int256 targetEquity = reserveTip.toInt256() + 3e6;
        assertLt(targetEquity, tip.nominalLiqFee.toInt256(), "target sits below nominal so the cap binds");
        uint256 targetHealth = uint256(targetEquity).fullMulDiv(E6, tip.value);
        capRatios.setMakerMarginRatios(uint24(targetHealth), MAKER_LIQ_RATIO, MAKER_BACKSTOP_RATIO);
        {
            int256 admission = tip.unrealizedPnl < 0 ? tip.settledMargin + tip.unrealizedPnl : tip.settledMargin;
            int256 excess = admission - targetEquity - 1e6;
            assertGt(excess, 0, "position has margin to withdraw toward the target");
            vm.prank(users.maker1);
            highLiqFeePerp.adjustMaker(makerMarginParams(highLiqFeeMakerPosId, -excess.toInt128()));
        }
        capRatios.setMakerMarginRatios(MAKER_INIT_RATIO, MAKER_LIQ_RATIO, MAKER_BACKSTOP_RATIO);

        PositionPreview memory before = highLiqFeePerp.previewPosition(highLiqFeeMakerPosId);
        assertGt(before.nominalLiqFee, 0);
        assertLt(before.nominalLiqFee, before.value, "nominal excludes the residual taker value");
        assertLt(
            before.equity, before.nominalLiqFee.toInt256(), "marked equity must sit below nominal for the cap to bind"
        );
        (, uint256 reserve) = _residualAfterFullRemoval(highLiqFeePerp, highLiqFeeMakerPosId, before.markPrice);
        assertGt(before.equity, reserve.toInt256(), "equity above the residual's buffer, so part of it is payable");

        uint128 badDebtBefore = highLiqFeePerp.solvencyState().badDebt;
        uint80 insuranceBefore = highLiqFeePerp.feeFund().insurance;
        uint256 recipientBefore = USDC.balanceOf(users.liquidationFeeRecipient);

        uint128 liquidityAmount = _fullMakerLiquidity(highLiqFeePerp, highLiqFeeMakerPosId);
        ConversionCap memory expected = _conversionCap(highLiqFeePerp, highLiqFeeMakerPosId, before);
        assertLt(expected.fee, before.nominalLiqFee, "cap binds");
        vm.expectEmit(address(highLiqFeePerp));
        emit IPerp.MakerLiquidated(highLiqFeeMakerPosId, users.liquidationFeeRecipient, liquidityAmount, expected.fee);
        vm.prank(users.liquidator);
        highLiqFeePerp.liquidateMaker(highLiqFeeMakerPosId, users.liquidationFeeRecipient, liquidityAmount);

        Position memory convertedPos = highLiqFeePerp.positions(highLiqFeeMakerPosId);
        Maker memory makerAfter = highLiqFeePerp.makerDetails(highLiqFeeMakerPosId);
        assertEq(makerAfter.liquidity, 0);
        assertTrue(convertedPos.delta.amount0() != 0, "converted, not true-closed");
        assertEq(highLiqFeePerp.solvencyState().badDebt, badDebtBefore, "no bad debt booked at conversion");
        assertEq(highLiqFeePerp.feeFund().insurance, insuranceBefore, "reward did not consume insurance");

        uint256 paid = USDC.balanceOf(users.liquidationFeeRecipient) - recipientBefore;
        assertEq(paid, expected.fee);
        assertEq(before.payableLiqFee, expected.fee);
        assertEq(highLiqFeePerp.previewPosition(highLiqFeeMakerPosId).equity, int256(expected.buffer));
    }

    /// @dev Inside the residual's taker liquidation buffer the conversion fee is zero, so the residual's forced close
    /// is paid from equity, not insurance or bad debt.
    function test_liquidateMaker_Conversion_FeeNeverTakesResidualBuffer() public {
        openTaker1();

        // mark moves against maker 1's uncovered short; once the EMAs settle, funding erodes equity to just below
        // the nominal fee (minute steps keep it above the residual's closing costs)
        updateBeacon(INITIAL_INDEX * 3 / 2);
        perp.touch();
        skip(1 days);
        perp.touch();
        int256 nominal = perp.previewPosition(posIds.maker1).nominalLiqFee.toInt256();
        _erodeUntilEquityBelow(posIds.maker1, nominal + 5e6, 1 hours);
        _erodeUntilEquityBelow(posIds.maker1, nominal, 1 minutes);

        PositionPreview memory before = perp.previewPosition(posIds.maker1);
        (, uint256 reserve) = _residualAfterFullRemoval(perp, posIds.maker1, before.markPrice);
        assertGt(before.equity, 0, "equity is still positive");
        assertLt(before.equity, before.nominalLiqFee.toInt256(), "equity sits below the nominal fee");
        assertLt(before.equity, reserve.toInt256(), "equity sits inside the residual's buffer");
        assertEq(before.payableLiqFee, 0, "preview reports no payable fee");

        uint256 recipientBefore = USDC.balanceOf(users.liquidationFeeRecipient);

        uint256 makerFee = _liquidateMakerAssertingFee(posIds.maker1, _fullMakerLiquidity(posIds.maker1));
        assertEq(makerFee, 0, "fee cannot take equity inside the buffer");
        assertEq(USDC.balanceOf(users.liquidationFeeRecipient), recipientBefore);

        PositionPreview memory converted = perp.previewPosition(posIds.maker1);
        assertFalse(converted.isMaker, "converted");
        assertEq(converted.equity, before.equity, "converted equity is untouched");
        assertTrue(converted.liquidatable, "residual is liquidatable as a taker");
    }

    /// @dev Partials reserve the same buffer, so partial + partial + convert extracts no more than one shot and leaves
    /// the residual the same buffer (up to V4 removal-rounding dust per step).
    function test_liquidateMaker_SplitLiquidationCannotDrainResidualBuffer() public {
        openTaker1();

        updateBeacon(INITIAL_INDEX * 3 / 2);
        perp.touch();
        skip(1 days);
        perp.touch();
        PositionPreview memory before = perp.previewPosition(posIds.maker1);
        (, uint256 reserve) = _residualAfterFullRemoval(perp, posIds.maker1, before.markPrice);
        // just below reserve + nominal, where the one-shot cap binds, yet above liqFee x value so partials still
        // improve health
        _erodeUntilEquityBelow(posIds.maker1, (reserve + before.nominalLiqFee).toInt256() - 0.2e6, 10 minutes);
        uint256 snapshot = vm.snapshotState();

        uint256 oneShotFee = _liquidateMakerAssertingFee(posIds.maker1, _fullMakerLiquidity(posIds.maker1));
        int256 oneShotEquity = perp.previewPosition(posIds.maker1).equity;
        assertEq(oneShotEquity, reserve.toInt256(), "one shot leaves exactly the buffer");
        vm.revertToState(snapshot);

        uint256 splitFee = _liquidateMakerAssertingFee(posIds.maker1, _fullMakerLiquidity(posIds.maker1) / 2);
        splitFee += _liquidateMakerAssertingFee(posIds.maker1, _fullMakerLiquidity(posIds.maker1) / 2);
        splitFee += _liquidateMakerAssertingFee(posIds.maker1, _fullMakerLiquidity(posIds.maker1));
        PositionPreview memory split = perp.previewPosition(posIds.maker1);
        assertFalse(split.isMaker, "converted");
        assertLe(splitFee, oneShotFee + SPLIT_DUST_TOLERANCE, "split cannot extract more than one shot");
        assertGe(split.equity, reserve.toInt256() - SPLIT_DUST_TOLERANCE.toInt256(), "split keeps the buffer");
    }

    function test_liquidateMaker_TrueClose_CapsFeeAtCashEquity() public {
        Perp highLiqFeePerp = createPerpWithLiqFee(2e6);
        uint256 posId = openMaker(highLiqFeePerp, flatMakerParams());

        PositionPreview memory before = highLiqFeePerp.previewPosition(posId);
        assertTrue(before.liquidatable);
        uint256 recipientBefore = USDC.balanceOf(users.liquidationFeeRecipient);
        uint256 ownerBefore = USDC.balanceOf(users.maker1);
        uint128 badDebtBefore = highLiqFeePerp.solvencyState().badDebt;

        uint128 liquidityAmount = _fullMakerLiquidity(highLiqFeePerp, posId);
        vm.expectEmit(address(highLiqFeePerp));
        emit IPerp.MakerLiquidated(posId, users.liquidationFeeRecipient, liquidityAmount, before.payableLiqFee);
        vm.prank(users.liquidator);
        highLiqFeePerp.liquidateMaker(posId, users.liquidationFeeRecipient, liquidityAmount);

        uint256 paid = USDC.balanceOf(users.liquidationFeeRecipient) - recipientBefore;
        uint256 ownerPaid = USDC.balanceOf(users.maker1) - ownerBefore;
        assertEq(highLiqFeePerp.positionOwner(posId), address(0), "true close burns the position");
        assertEq(highLiqFeePerp.solvencyState().badDebt, badDebtBefore);
        assertEq(paid, uint256(before.equity));
        assertEq(ownerPaid, 0, "cap takes remaining cash");
    }

    function test_liquidateMaker_TrueClose_PaysResidualEquityToOwner() public {
        Perp targetPerp = createPerpWithLiqFee(0.9e6);
        upgradeToPerpMock(targetPerp);
        SettableFunding fixedFunding = new SettableFunding();
        vm.label(address(fixedFunding), "SettableFunding");
        fixedFunding.setRate(0.01e18);
        vm.prank(address(governor));
        targetPerp.setFundingModule(fixedFunding);
        skip(1 hours);
        targetPerp.touch();
        uint256 posId = openMaker(targetPerp, flatMakerParams());
        assertNotEq(PerpMock(address(targetPerp)).tickInfo(FLAT_TICK_LOWER).cumlFundingOppX96, 0);
        assertNotEq(PerpMock(address(targetPerp)).tickInfo(FLAT_TICK_UPPER).cumlFundingOppX96, 0);
        PositionPreview memory preview = targetPerp.previewPosition(posId);
        Maker memory maker = targetPerp.makerDetails(posId);
        BalanceDelta removed = _removedPrincipal(targetPerp, maker, maker.liquidity);
        BalanceDelta closingDelta = targetPerp.positions(posId).delta + removed;
        assertEq(closingDelta.amount0(), 0, "fixture has no residual perp leg");
        uint256 ownerPayout = uint256(preview.equity) - preview.payableLiqFee;
        assertGt(ownerPayout, 0, "owner receives residual equity");
        FundingState memory fundingBefore = targetPerp.fundingState();
        PhysicalCapacity memory physicalBefore = PerpMock(address(targetPerp)).rawPhysicalCapacity();
        uint128 totalMarginBefore = targetPerp.solvencyState().totalMargin;
        uint256 ownerBefore = USDC.balanceOf(users.maker1);
        uint256 recipientBefore = USDC.balanceOf(users.liquidationFeeRecipient);
        uint256 perpBefore = USDC.balanceOf(address(targetPerp));

        vm.expectEmit(address(targetPerp));
        emit IPerp.PhysicalCapacityUpdated(_removalPhysical(targetPerp, maker, maker.liquidity));
        vm.expectEmit(address(targetPerp));
        emit IPerp.TickDeleted(FLAT_TICK_LOWER);
        vm.expectEmit(address(targetPerp));
        emit IPerp.TickDeleted(FLAT_TICK_UPPER);
        vm.expectEmit(address(targetPerp));
        emit IPerp.MarginTransferred(-(ownerPayout).toInt128(), totalMarginBefore - uint128(ownerPayout));
        vm.expectEmit(address(targetPerp));
        emit IPerp.MakerClosed(
            posId,
            users.maker1,
            0,
            0,
            preview.pendingFunding,
            preview.pendingLpFees,
            closingDelta,
            0,
            0,
            0,
            MakerFunding(0, 0)
        );
        vm.expectEmit(address(targetPerp));
        emit IPerp.MakerLiquidated(posId, users.liquidationFeeRecipient, maker.liquidity, preview.payableLiqFee);
        vm.expectEmit(address(targetPerp));
        emit IPerp.MarginTransferred(
            -(preview.payableLiqFee).toInt128(),
            totalMarginBefore - uint256(preview.equity).toUint128()
        );
        vm.expectEmit(address(targetPerp));
        emit IPerp.PositionOwnerUpdated(posId, users.maker1, address(0));
        vm.prank(users.liquidator);
        targetPerp.liquidateMaker(posId, users.liquidationFeeRecipient, maker.liquidity);

        TickInfo memory emptyTick;
        assertEq(abi.encode(PerpMock(address(targetPerp)).tickInfo(FLAT_TICK_LOWER)), abi.encode(emptyTick));
        assertEq(abi.encode(PerpMock(address(targetPerp)).tickInfo(FLAT_TICK_UPPER)), abi.encode(emptyTick));
        Maker memory emptyMaker;
        assertEq(abi.encode(targetPerp.positions(posId)), abi.encode(Position(BalanceDelta.wrap(0), 0, 0)));
        assertEq(abi.encode(targetPerp.makerDetails(posId)), abi.encode(emptyMaker));
        assertEq(abi.encode(targetPerp.takerDetails(posId)), abi.encode(Taker(0, 0)));
        _assertRemovalLedgers(targetPerp, maker, maker.liquidity, removed, fundingBefore, physicalBefore);
        assertEq(targetPerp.solvencyState().badDebt, 0);
        assertEq(targetPerp.solvencyState().totalMargin, totalMarginBefore - uint256(preview.equity));
        assertEq(USDC.balanceOf(users.maker1), ownerBefore + ownerPayout);
        assertEq(USDC.balanceOf(users.liquidationFeeRecipient), recipientBefore + preview.payableLiqFee);
        assertEq(USDC.balanceOf(address(targetPerp)), perpBefore - uint256(preview.equity));
        assertEq(targetPerp.positionOwner(posId), address(0));
    }

    function test_liquidateMaker_AllowedAboveEconomicCapacity() public {
        uint128 shortCap = perp.capacity().short;
        openTaker(takerParams(users.taker2, TAKER_2_MARGIN, -shortCap.toInt256() * 3 / 5));

        moveIndexAndSettle(perp, INITIAL_INDEX * 1 / 2, 2 weeks);

        uint128 liquidityAmount = _fullMakerLiquidity(posIds.maker1);

        vm.prank(users.liquidator);
        perp.liquidateMaker(posIds.maker1, users.liquidationFeeRecipient, liquidityAmount);
        assertEq(perp.makerDetails(posIds.maker1).liquidity, 0);
        assertGt(perp.openInterest().short, perp.capacity().short);
    }

    function test_liquidateMaker_SplitFeesTelescope_LongResidual() public {
        _openLongResidualLiquidatableMaker();

        _assertSplitFeesTelescope(posIds.maker1, _shares([10, 10, 0, 0]));
        // ends in a conversion
        _assertSplitFeesTelescope(posIds.maker1, _shares([30, 70, 0, 0]));
    }

    function test_liquidateMaker_SplitFeesTelescope_ShortResidual() public {
        openTaker1();

        // the long taker leaves the maker net short; funding erodes it to liquidatable
        updateBeacon(INITIAL_INDEX * 3 / 2);
        perp.touch();

        uint128 liquidity = _fullMakerLiquidity(posIds.maker1);
        vm.prank(users.maker1);
        perp.adjustMaker(adjustMakerParams(posIds.maker1, 0, -int128(liquidity / 2)));

        _erodeUntilHealthBelow(posIds.maker1, 0.4e6, 1 hours);

        Position memory shortPos = perp.positions(posIds.maker1);
        Maker memory shortMaker = perp.makerDetails(posIds.maker1);
        (, uint160 sqrtAmmPrice,,) = perp.poolState();
        (uint256 rangePerps, uint256 rangeUsd) =
            principalAmounts(shortMaker.tickLower, shortMaker.tickUpper, shortMaker.liquidity, sqrtAmmPrice, false);
        uint256 debtPerps = shortPos.delta.amount0().abs();
        assertGt(debtPerps, rangePerps, "maker must be net short");
        uint256 markPrice = perp.previewPosition(posIds.maker1).markPrice;
        uint256 rangeValue = rangePerps.fullMulDiv(markPrice, Q96) + rangeUsd;
        // value = max(inventory, debt); removals shrink the inventory faster, so the splits cross over to the debt
        assertLt(debtPerps.fullMulDiv(markPrice, Q96), rangeValue, "inventory must set the value initially");
        assertGt(
            (debtPerps - rangePerps / 2).fullMulDiv(markPrice, Q96) * 2,
            rangeValue,
            "debt must set the value after the first half"
        );

        _assertSplitFeesTelescope(posIds.maker1, _shares([50, 50, 0, 0]));
        _assertSplitFeesTelescope(posIds.maker1, _shares([30, 30, 40, 0]));
    }

    function test_liquidateMaker_SplitFeesDoNotChargeAmount0RoundingLoss() public {
        _openLongResidualLiquidatableMaker();

        FlatMarginRatios highMakerLiq = new FlatMarginRatios(
            MAKER_INIT_RATIO, 0.999999e6, MAKER_BACKSTOP_RATIO, TAKER_INIT_RATIO, TAKER_LIQ_RATIO, TAKER_BACKSTOP_RATIO
        );
        vm.label(address(highMakerLiq), "HighMakerLiqRatios");
        vm.prank(address(governor));
        perp.setMarginRatiosModule(highMakerLiq);
        updateBeacon(MAX_INDEX_X96);
        assertTrue(perp.previewPosition(posIds.maker1).liquidatable, "high-mark maker must be liquidatable");

        Maker memory maker = perp.makerDetails(posIds.maker1);
        (, uint160 sqrtAmmPrice,,) = perp.poolState();
        uint128 splitLiquidity;
        uint256 splitPerps;
        uint256 oneShotPerps;
        for (uint128 candidate = 10_000_000; candidate < 10_001_000; ++candidate) {
            (splitPerps,) = principalAmounts(maker.tickLower, maker.tickUpper, candidate, sqrtAmmPrice, false);
            (oneShotPerps,) = principalAmounts(maker.tickLower, maker.tickUpper, candidate * 2, sqrtAmmPrice, false);
            if (oneShotPerps == splitPerps * 2 + 1) {
                splitLiquidity = candidate;
                break;
            }
        }
        assertGt(splitLiquidity, 0, "no amount0-rounding counterexample found");
        assertEq(oneShotPerps, splitPerps * 2 + 1, "setup must lose one perp atom only when split");

        uint256 snapshot = vm.snapshotState();
        uint256 splitFee = _liquidateMakerAssertingFee(posIds.maker1, splitLiquidity);
        splitFee += _liquidateMakerAssertingFee(posIds.maker1, splitLiquidity);
        vm.revertToState(snapshot);

        uint256 oneShotFee = _liquidateMakerAssertingFee(posIds.maker1, splitLiquidity * 2);
        vm.revertToState(snapshot);

        assertLe(splitFee, oneShotFee + FEE_ROUNDING_TOLERANCE_PER_CALL * 2, "split fee charged pool-rounding PnL loss");
    }

    /// @dev Maker fee plus the converted residual's taker fee never double-charges the pre-conversion value.
    function test_liquidateMaker_ResidualFeeChargedOnceAcrossConversion() public {
        // deep liquidity keeps the residual's forced close cheap enough to pay its full fee
        openMaker(
            makerParams(
                users.maker2, 10 * MAKER_2_MARGIN, MAKER_2_TICK_LOWER, MAKER_2_TICK_UPPER, 10 * MAKER_2_LIQUIDITY
            )
        );
        openTaker(takerParams(users.taker1, 30e6, 2e6));

        // neither cap binds: the maker fee clears the reserved buffer and the residual still pays its own fee
        updateBeacon(INITIAL_INDEX * 3 / 2);
        perp.touch();
        skip(1 days);
        perp.touch();
        PositionPreview memory makerBefore = perp.previewPosition(posIds.maker1);
        (uint256 residualVal, uint256 reserve) = _residualAfterFullRemoval(perp, posIds.maker1, makerBefore.markPrice);
        // below maker nominal + taker nominal + reserve, so the converted residual is liquidatable
        _erodeUntilEquityBelow(
            posIds.maker1,
            (makerBefore.nominalLiqFee + residualVal.fullMulDiv(fees.liqFee(), E6) + reserve).toInt256(),
            5 minutes
        );
        makerBefore = perp.previewPosition(posIds.maker1);
        assertGe(makerBefore.equity - reserve.toInt256(), makerBefore.nominalLiqFee.toInt256(), "reserve does not bind");
        uint256 makerFee = _liquidateMakerAssertingFee(posIds.maker1, _fullMakerLiquidity(posIds.maker1));
        assertEq(makerFee, makerBefore.nominalLiqFee, "maker fee is the preview's uncapped nominal");

        PositionPreview memory takerBefore = perp.previewPosition(posIds.maker1);
        assertFalse(takerBefore.isMaker, "converted");
        assertTrue(takerBefore.liquidatable, "residual is liquidatable as a taker");
        uint128 amount = fullTakerAmount(posIds.maker1);
        vm.expectEmit(address(perp));
        emit IPerp.TakerLiquidated(posIds.maker1, users.liquidationFeeRecipient, amount, takerBefore.nominalLiqFee);
        uint256 recipientBefore = USDC.balanceOf(users.liquidationFeeRecipient);
        vm.prank(users.liquidator);
        perp.liquidateTaker(posIds.maker1, users.liquidationFeeRecipient, amount);
        uint256 takerFee = USDC.balanceOf(users.liquidationFeeRecipient) - recipientBefore;
        assertEq(takerFee, takerBefore.nominalLiqFee, "taker fee is the preview's uncapped nominal");
        assertEq(perp.positionOwner(posIds.maker1), address(0));

        // Mark-based maker fee plus the residual's taker fee must not double-charge the pre-conversion value.
        // When the pool sits away from the mark, settlement returns live inventory while the maker fee uses mark
        // inventory, so the sum can be strictly less than value × rate — never more.
        assertLe(
            makerFee + takerFee,
            makerBefore.value.fullMulDiv(fees.liqFee(), E6) + FEE_ROUNDING_TOLERANCE_PER_CALL * 2,
            "residual value is never double-charged"
        );
    }

    function test_liquidateMaker_TrueClose_AccountsBadDebt() public {
        uint256 id = openMaker(flatMakerParams());
        PerpMock(address(perp)).setPositionMargin(id, 0);
        PositionPreview memory pv = perp.previewPosition(id);
        assertEq(pv.equity, -1);
        SolvencyState memory before = perp.solvencyState();
        FeeFund memory feesBefore = perp.feeFund();
        uint256 owner = USDC.balanceOf(users.maker1);
        uint256 recipient = USDC.balanceOf(users.liquidationFeeRecipient);
        uint256 perpBalance = USDC.balanceOf(address(perp));
        vm.expectEmit(address(perp));
        emit IPerp.BadDebtAccounted(1, 0, feesBefore.insurance, before.badDebt + 1);
        vm.expectEmit(address(perp));
        emit IPerp.MarginTransferred(0, before.totalMargin);
        vm.expectEmit(address(perp));
        emit IPerp.MakerClosed(id, users.maker1, 0, 0, 0, 0, toBalanceDelta(0, -1), 0, 0, 0, MakerFunding(0, 0));
        vm.expectEmit(address(perp));
        emit IPerp.MakerLiquidated(id, users.liquidationFeeRecipient, FLAT_LIQUIDITY, 0);
        vm.expectEmit(address(perp));
        emit IPerp.MarginTransferred(0, before.totalMargin);
        vm.expectEmit(address(perp));
        emit IPerp.PositionOwnerUpdated(id, users.maker1, address(0));
        vm.prank(users.liquidator);
        perp.liquidateMaker(id, users.liquidationFeeRecipient, FLAT_LIQUIDITY);
        assertEq(perp.solvencyState().badDebt, before.badDebt + 1);
        assertEq(perp.solvencyState().totalMargin, before.totalMargin);
        assertEq(abi.encode(perp.feeFund()), abi.encode(feesBefore));
        Position memory emptyPosition;
        Maker memory emptyMaker;
        assertEq(abi.encode(perp.positions(id)), abi.encode(emptyPosition));
        assertEq(abi.encode(perp.makerDetails(id)), abi.encode(emptyMaker));
        assertEq(perp.positionOwner(id), address(0));
        assertEq(USDC.balanceOf(users.maker1), owner);
        assertEq(USDC.balanceOf(users.liquidationFeeRecipient), recipient);
        assertEq(USDC.balanceOf(address(perp)), perpBalance);
    }

    // Helpers

    /// @dev Compares split and one-shot removal from the same snapshot.
    function _assertSplitFeesTelescope(uint256 posId, uint256[] memory sharesPct) internal {
        uint128 liquidity = _fullMakerLiquidity(posId);
        uint256 snapshot = vm.snapshotState();

        uint256 splitTotal;
        uint128 liquidityRemoved;
        for (uint256 i; i < sharesPct.length; ++i) {
            uint128 amount = uint128(uint256(liquidity) * sharesPct[i] / 100);
            liquidityRemoved += amount;
            splitTotal += _liquidateMakerAssertingFee(posId, amount);
        }
        vm.revertToState(snapshot);

        uint256 oneShot = _liquidateMakerAssertingFee(posId, liquidityRemoved);
        vm.revertToState(snapshot);

        assertLe(
            splitTotal, oneShot + sharesPct.length * FEE_ROUNDING_TOLERANCE_PER_CALL, "split fees exceed one-shot fee"
        );
    }

    /// @dev Liquidates `liquidityAmount` of a maker on the default market, asserting the fee it pays against the
    /// mark-based nominal capped at the residual's taker liquidation buffer, and returns that fee.
    function _liquidateMakerAssertingFee(uint256 posId, uint128 liquidityAmount) internal returns (uint256 fee) {
        PositionPreview memory pv = perp.previewPosition(posId);
        Position memory pos = perp.positions(posId);
        Maker memory maker = perp.makerDetails(posId);
        uint256 nominal = PerpLogic.makerMarkLiqFeeBase(
                pos.delta,
                TickMath.getSqrtPriceAtTick(maker.tickLower),
                TickMath.getSqrtPriceAtTick(maker.tickUpper),
                maker.liquidity,
                liquidityAmount,
                pv.markPrice
            ).fullMulDiv(perp.modules().fees.liqFee(), E6);
        BalanceDelta residual = pos.delta + _removedPrincipal(perp, maker, liquidityAmount)
            + _removedPrincipal(perp, maker, maker.liquidity - liquidityAmount);
        (uint256 value, int256 pnl) = PerpLogic.valPnl(residual, pv.markPrice);
        (, uint24 liqMr,) = perp.modules().marginRatios.takerMarginRatios();
        int256 cap = pv.settledMargin + pnl - int256(value.fullMulDivUp(liqMr, E6));
        fee = PerpLogic.capLiqFee(nominal, cap);
        uint256 recipientBefore = USDC.balanceOf(users.liquidationFeeRecipient);
        uint256 perpBefore = USDC.balanceOf(address(perp));
        vm.expectEmit(address(perp));
        emit IPerp.MakerLiquidated(posId, users.liquidationFeeRecipient, liquidityAmount, fee);
        vm.prank(users.liquidator);
        perp.liquidateMaker(posId, users.liquidationFeeRecipient, liquidityAmount);
        assertEq(USDC.balanceOf(users.liquidationFeeRecipient), recipientBefore + fee);
        assertEq(USDC.balanceOf(address(perp)), perpBefore - fee);
    }

    /// @dev Creates a liquidatable maker with a long residual and remaining USD inventory.
    function _openLongResidualLiquidatableMaker() internal {
        openTaker(takerParams(users.taker2, TAKER_2_MARGIN, -1e6));

        uint128 liquidity = _fullMakerLiquidity(posIds.maker1);
        vm.prank(users.maker1);
        perp.adjustMaker(adjustMakerParams(posIds.maker1, 0, -int128(liquidity * 85 / 100)));
        assertGt(perp.positions(posIds.maker1).delta.amount0(), 0, "long residual");

        // past the threshold so every partial in a split stays eligible
        updateBeacon(INITIAL_INDEX / 2);
        perp.touch();
        _erodeUntilHealthBelow(posIds.maker1, 0.85e6, 1 hours);
    }

    function _erodeUntilHealthBelow(uint256 posId, uint256 healthRatio, uint256 step) internal {
        for (uint256 i; i < 120 days / step; ++i) {
            if (_healthBelow(posId, healthRatio)) break;
            skip(step);
            perp.touch();
        }
        assertTrue(_healthBelow(posId, healthRatio), "health never eroded to target");
        assertTrue(perp.previewPosition(posId).liquidatable, "position not liquidatable");
    }

    function _healthBelow(uint256 posId, uint256 healthRatio) internal view returns (bool) {
        PositionPreview memory pv = perp.previewPosition(posId);
        return pv.equity < pv.value.fullMulDiv(healthRatio, E6).toInt256();
    }

    /// @dev The residual a full removal would leave, valued at mark, and its taker liquidation buffer.
    function _residualAfterFullRemoval(
        Perp targetPerp,
        uint256 posId,
        uint256 markPrice
    )
        internal
        view
        returns (uint256 residualVal, uint256 reserve)
    {
        Maker memory maker = targetPerp.makerDetails(posId);
        BalanceDelta residual =
            targetPerp.positions(posId).delta + _removedPrincipal(targetPerp, maker, maker.liquidity);
        residualVal = int256(residual.amount0()).abs().fullMulDiv(markPrice, Q96);
        (, uint24 takerLiqMr,) = targetPerp.modules().marginRatios.takerMarginRatios();
        reserve = residualVal.fullMulDivUp(takerLiqMr, E6);
    }

    function _erodeUntilEquityBelow(uint256 posId, int256 targetEquity, uint256 step) internal {
        for (uint256 i; i < 120 days / step; ++i) {
            if (perp.previewPosition(posId).equity < targetEquity) break;
            skip(step);
            perp.touch();
        }
        PositionPreview memory pv = perp.previewPosition(posId);
        assertLt(pv.equity, targetEquity, "equity never eroded to target");
        assertTrue(pv.liquidatable, "position not liquidatable");
    }

    function _shares(uint8[4] memory pcts) internal pure returns (uint256[] memory shares) {
        uint256 count;
        while (count < 4 && pcts[count] != 0) ++count;
        shares = new uint256[](count);
        for (uint256 i; i < count; ++i) {
            shares[i] = pcts[i];
        }
    }

    function _fullMakerLiquidity(uint256 posId) internal view returns (uint128) {
        return perp.makerDetails(posId).liquidity;
    }

    function _fullMakerLiquidity(Perp targetPerp, uint256 posId) internal view returns (uint128) {
        return targetPerp.makerDetails(posId).liquidity;
    }

    function _makerAtLiquidationThreshold(bool belowThreshold) internal returns (Perp targetPerp, uint256 posId) {
        SettableMarginRatios ratios = new SettableMarginRatios();
        vm.label(address(ratios), "SettableMarginRatios");
        Modules memory m = modules;
        m.marginRatios = ratios;
        targetPerp = createPerp(m);
        posId = openMaker(targetPerp, flatMakerParams());
        PositionPreview memory pv = targetPerp.previewPosition(posId);
        uint24 health = uint24(uint256(pv.equity - pv.nominalLiqFee.toInt256()).fullMulDiv(E6, pv.value));
        ratios.setMakerMarginRatios(health + 2, health + (belowThreshold ? 1 : 0), health - 1);
    }

    function _removedPrincipal(Perp _perp, Maker memory maker, uint128 liquidity) internal view returns (BalanceDelta) {
        (, uint160 sqrtPrice,,) = _perp.poolState();
        return removeLiquidityDelta(maker.tickLower, maker.tickUpper, liquidity, sqrtPrice);
    }

    // Check that this action applies the shared liquidity-accounting helpers to the exact removed inventory.
    function _assertRemovalLedgers(
        Perp _perp,
        Maker memory maker,
        uint128 liquidity,
        BalanceDelta removed,
        FundingState memory fundingBefore,
        PhysicalCapacity memory physicalBefore
    )
        internal
        view
    {
        (, uint160 sqrtPrice,,) = _perp.poolState();
        uint160 sqrtLower = TickMath.getSqrtPriceAtTick(maker.tickLower);
        uint160 sqrtUpper = TickMath.getSqrtPriceAtTick(maker.tickUpper);
        FundingState memory afterFunding = _perp.fundingState();
        assertEq(afterFunding.baseX96, fundingBefore.baseX96 + int256(removed.amount0()) * INT_Q96);
        assertEq(
            afterFunding.inventoryX96,
            fundingBefore.inventoryX96 - int256(uint256(liquidity))
                * PerpFundingLogic.inventoryPerLiquidityX96(sqrtPrice, sqrtLower, sqrtUpper)
        );
        assertEq(afterFunding.makerLiquidity, fundingBefore.makerLiquidity - liquidity);
        (uint256 aboveX64, uint256 belowX64) = PerpLogic.calcCapacityX64(sqrtPrice, sqrtLower, sqrtUpper, liquidity);
        PhysicalCapacity memory afterPhysical = PerpMock(address(_perp)).rawPhysicalCapacity();
        assertEq(
            afterPhysical.longCloseX64,
            afterFunding.makerLiquidity == 0 ? 0 : physicalBefore.longCloseX64.zeroFloorSub(belowX64)
        );
        assertEq(
            afterPhysical.shortCloseX64,
            afterFunding.makerLiquidity == 0 ? 0 : physicalBefore.shortCloseX64.zeroFloorSub(aboveX64)
        );
    }

    function _removalPhysical(
        Perp _perp,
        Maker memory maker,
        uint128 liquidity
    )
        internal
        view
        returns (PhysicalCapacity memory raw)
    {
        if (_perp.fundingState().makerLiquidity == liquidity) return PhysicalCapacity(0, 0);
        (, uint160 sqrtPrice,,) = _perp.poolState();
        raw = PerpMock(address(_perp)).rawPhysicalCapacity();
        PhysicalCapacity memory contribution =
            physicalCapacityX64(maker.tickLower, maker.tickUpper, liquidity, sqrtPrice);
        raw.longCloseX64 = raw.longCloseX64.zeroFloorSub(contribution.longCloseX64);
        raw.shortCloseX64 = raw.shortCloseX64.zeroFloorSub(contribution.shortCloseX64);
    }

    function _conversionCap(
        Perp _perp,
        uint256 id,
        PositionPreview memory pv
    )
        internal
        view
        returns (ConversionCap memory expected)
    {
        Maker memory maker = _perp.makerDetails(id);
        BalanceDelta residual = _perp.positions(id).delta + _removedPrincipal(_perp, maker, maker.liquidity);
        (uint256 value, int256 pnl) = PerpLogic.valPnl(residual, pv.markPrice);
        (, uint24 liqMr,) = _perp.modules().marginRatios.takerMarginRatios();
        expected.buffer = value.fullMulDivUp(liqMr, E6);
        expected.fee = PerpLogic.capLiqFee(pv.nominalLiqFee, pv.settledMargin + pnl - int256(expected.buffer));
    }
}

/// @dev The liquidation event reports the gross reward.
/// Controller claims contain the payout after the debt haircut.
contract LiquidateMakerPreviewTest is Base {
    using FixedPointMathLib for *;
    using SafeTransferLib for address;

    struct EscrowedCloseExpected {
        SolvencyState solvency;
        uint128 liquidity;
        uint256 gross;
        uint256 ownerGross;
        uint256 ownerHaircut;
        uint256 ownerNet;
        uint256 debtAfterOwner;
        uint256 rewardHaircut;
        uint256 rewardNet;
        uint256 ownerBefore;
        uint256 recipientBefore;
        uint256 perpBefore;
    }

    function setUp() public override {
        super.setUp();
        FlatFees highFees = new FlatFees(C_FEE, INS_FEE, LP_FEE, 0.01e18, 0.01e18, 1e6);
        vm.label(address(highFees), "HighLiquidationFees");
        vm.prank(address(governor));
        perp.setFeesModule(highFees);
    }

    function test_liquidateMaker_TrueClose_PreviewQuotesGrossBeforeHaircutAndEscrow() public {
        Perp targetPerp = perp;
        {
            openMaker(targetPerp, maker1Params());
            openMaker(targetPerp, maker2Params());
            uint256 thinId = openTaker(targetPerp, taker1Params());
            moveIndexAndSettle(targetPerp, INITIAL_INDEX / 2, 1 days);
            uint128 thinAmount = fullTakerAmount(targetPerp, thinId);
            vm.prank(users.liquidator);
            targetPerp.liquidateTaker(thinId, users.liquidationFeeRecipient, thinAmount);
            assertGt(targetPerp.solvencyState().badDebt, 0, "a real close establishes debt");
            updateBeacon(INITIAL_INDEX);
            targetPerp.touch();
        }
        uint256 id = openMaker(targetPerp, flatMakerParams());
        EscrowedCloseExpected memory e;
        {
            PositionPreview memory pv = targetPerp.previewPosition(id);
            Maker memory maker = targetPerp.makerDetails(id);
            (, uint160 sqrtPrice,,) = targetPerp.poolState();
            BalanceDelta closingDelta = targetPerp.positions(id).delta
                + removeLiquidityDelta(maker.tickLower, maker.tickUpper, maker.liquidity, sqrtPrice);
            assertEq(closingDelta.amount0(), 0, "true close has no valuation allowance");
            assertTrue(pv.liquidatable);
            e.liquidity = maker.liquidity;
            e.gross = pv.payableLiqFee;
            e.ownerGross = uint256(pv.equity) - e.gross;
        }
        e.solvency = targetPerp.solvencyState();
        e.ownerHaircut = e.ownerGross
            .fullMulDivUp(e.solvency.badDebt, uint256(e.solvency.totalMargin) + e.solvency.badDebt)
            .min(e.solvency.badDebt);
        e.ownerNet = e.ownerGross - e.ownerHaircut;
        e.debtAfterOwner = e.solvency.badDebt - e.ownerHaircut;
        e.rewardHaircut = e.gross
            .fullMulDivUp(e.debtAfterOwner, uint256(e.solvency.totalMargin) - e.ownerNet + e.debtAfterOwner)
            .min(e.debtAfterOwner);
        e.rewardNet = e.gross - e.rewardHaircut;
        assertGt(e.ownerNet, 0);
        assertGt(e.rewardNet, 0);
        assertGt(e.rewardHaircut, 0, "gross reward and queued amount must differ");
        WithdrawalController escrow = WithdrawalController(targetPerp.withdrawalController());
        vm.prank(users.perpOwner);
        escrow.lowerRateLimit(0, 0);
        e.ownerBefore = USDC.balanceOf(users.maker1);
        e.recipientBefore = USDC.balanceOf(users.liquidationFeeRecipient);
        e.perpBefore = USDC.balanceOf(address(targetPerp));
        vm.expectEmit(address(targetPerp));
        emit IPerp.LossSocialized(e.ownerGross, e.ownerHaircut, uint128(e.debtAfterOwner));
        vm.expectEmit(address(escrow));
        emit IWithdrawalController.ClaimCreated(1, users.maker1, uint128(e.ownerNet));
        vm.expectEmit(address(targetPerp));
        emit IPerp.MakerLiquidated(id, users.liquidationFeeRecipient, e.liquidity, e.gross);
        vm.expectEmit(address(targetPerp));
        emit IPerp.LossSocialized(e.gross, e.rewardHaircut, uint128(e.debtAfterOwner - e.rewardHaircut));
        vm.expectEmit(address(escrow));
        emit IWithdrawalController.ClaimCreated(2, users.liquidationFeeRecipient, uint128(e.rewardNet));
        vm.prank(users.liquidator);
        targetPerp.liquidateMaker(id, users.liquidationFeeRecipient, e.liquidity);

        {
            (uint128 original, uint128 current, address recipient,,,) = escrow.claims(1);
            assertEq(original, e.ownerNet);
            assertEq(current, e.ownerNet);
            assertEq(recipient, users.maker1);
        }
        {
            (uint128 original, uint128 current, address recipient,,,) = escrow.claims(2);
            assertEq(original, e.rewardNet);
            assertEq(current, e.rewardNet);
            assertEq(recipient, users.liquidationFeeRecipient);
        }
        assertEq(escrow.totalReserved(), e.ownerNet + e.rewardNet);
        assertEq(USDC.balanceOf(address(escrow)), e.ownerNet + e.rewardNet);
        assertEq(USDC.balanceOf(address(targetPerp)), e.perpBefore - e.ownerNet - e.rewardNet);
        assertEq(USDC.balanceOf(users.maker1), e.ownerBefore);
        assertEq(USDC.balanceOf(users.liquidationFeeRecipient), e.recipientBefore);
        assertEq(targetPerp.solvencyState().badDebt, e.debtAfterOwner - e.rewardHaircut);
        assertEq(targetPerp.solvencyState().totalMargin, uint256(e.solvency.totalMargin) - e.ownerNet - e.rewardNet);
        assertEq(targetPerp.positionOwner(id), address(0));
    }
}
