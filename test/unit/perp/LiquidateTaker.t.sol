// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { SqrtPriceMath } from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import { toBalanceDelta } from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady/src/utils/SafeCastLib.sol";
import { SafeTransferLib } from "solady/src/utils/SafeTransferLib.sol";
import { IPerp } from "src/interfaces/IPerp.sol";
import { IPriceImpact } from "src/interfaces/modules/IPriceImpact.sol";
import { IPricing } from "src/interfaces/modules/IPricing.sol";
import { E6, INT_Q96, MAX_PROTOCOL_FEE, Q96, USDC } from "src/libraries/Constants.sol";
import { Errors } from "src/libraries/Errors.sol";
import {
    BalanceDelta,
    Cumulatives,
    FeeFund,
    FundingState,
    Modules,
    OpenInterest,
    PhysicalCapacity,
    Position,
    PositionPreview,
    SolvencyState,
    SwapResult,
    Taker
} from "src/libraries/Structs.sol";

import { Base } from "test/Base.sol";
import { IPerpMock } from "test/mocks/IPerpMock.sol";
import { TakerActionExpected } from "test/utils/TakerActionExpected.sol";
import { FlatFees } from "../../mocks/Fees.sol";
import { SettableFunding } from "../../mocks/Funding.sol";
import { SettableMarginRatios } from "../../mocks/MarginRatios.sol";
import { NarrowPriceImpact, WidePriceImpact } from "../../mocks/PriceImpact.sol";
import { SpotIndexPricing } from "../../mocks/Pricing.sol";

contract LiquidateTakerTest is Base {
    using SafeCastLib for *;
    using SafeTransferLib for address;
    using FixedPointMathLib for *;

    struct RewardHaircut {
        uint256 fee;
        uint256 haircut;
        uint256 debt;
        uint256 total;
    }

    /// @dev State before a taker liquidation on the default market's maker 1 range and its expected settlement, swap,
    /// payouts and effects. Each scenario sets only the fields it asserts.
    struct LiquidationExpected {
        Position before;
        Cumulatives cumls;
        int256 funding;
        uint256 utilization;
        uint256 reserve;
        SwapResult swap;
        BalanceDelta netDelta;
        OpenInterest oi;
        PhysicalCapacity physical;
        int256 inventoryAfter;
        FundingState fundedBefore;
        SolvencyState solvencyBefore;
        FeeFund fundBefore;
        uint256 ownerBefore;
        uint256 recipientBefore;
        uint256 liquidatorBefore;
        uint256 perpBefore;
        uint256 reward;
        uint256 ownerPayout;
        uint256 insuranceAvailable;
        uint256 deficit;
        uint256 covered;
    }

    // the production-module book of `_openProductionTaker`: a deep maker2 range and a 24-perp taker
    uint128 internal constant DEEP_BOOK_MARGIN = 10_000_000e6;
    uint128 internal constant DEEP_BOOK_LIQUIDITY = 2e10;
    uint128 internal constant PRODUCTION_TAKER_MARGIN = 150e6;
    int256 internal constant PRODUCTION_TAKER_SIZE = 24e6;

    // margin of the overmargined trades that move the pool to a target price
    uint128 internal constant MOVER_MARGIN = 100_000e6;

    function setUp() public override {
        super.setUp();
        openMaker1();
        openMaker2();
        openTaker1();
        openTaker2();
    }

    // Reverts

    function test_liquidateTaker_Reverts_PositionDoesNotExist() public {
        expectRevert_PositionDoesNotExist(
            users.liquidator, abi.encodeCall(perp.liquidateTaker, (posIds.taker2 + 1, users.liquidationFeeRecipient, 1))
        );
    }

    function test_liquidateTaker_Reverts_NonTakerPosition() public {
        expectRevert_NonTakerPosition(
            users.liquidator, abi.encodeCall(perp.liquidateTaker, (posIds.maker1, users.liquidationFeeRecipient, 1))
        );
    }

    function test_liquidateTaker_Reverts_ZeroDelta() public {
        vm.expectRevert(Errors.ZeroDelta.selector);
        vm.prank(users.liquidator);
        perp.liquidateTaker(posIds.taker1, users.liquidationFeeRecipient, 0);
    }

    function test_liquidateTaker_Reverts_MaxAmtExceeded() public {
        uint128 perpAmount = fullTakerAmount(posIds.taker1) + 1;
        vm.expectRevert(Errors.MaxAmtExceeded.selector);
        vm.prank(users.liquidator);
        perp.liquidateTaker(posIds.taker1, users.liquidationFeeRecipient, perpAmount);
    }

    function test_liquidateTaker_Reverts_NotLiquidatable_HealthEqualsLiquidationRatio() public {
        SettableMarginRatios ratios = installSettableMarginRatios();
        PositionPreview memory preview = perp.previewPosition(posIds.taker1);
        uint24 healthAfterFee =
            uint24(uint256(preview.equity - int256(preview.nominalLiqFee)).fullMulDiv(E6, preview.value));
        ratios.setTakerMarginRatios(healthAfterFee + 2, healthAfterFee, 1);
        uint128 amount = fullTakerAmount(posIds.taker1);

        vm.expectRevert(Errors.NotLiquidatable.selector);
        vm.prank(users.liquidator);
        perp.liquidateTaker(posIds.taker1, users.liquidationFeeRecipient, amount);

        ratios.setTakerMarginRatios(healthAfterFee + 2, healthAfterFee + 1, 1);
        vm.prank(users.liquidator);
        perp.liquidateTaker(posIds.taker1, users.liquidationFeeRecipient, amount);
    }

    function test_liquidateTaker_Reverts_NegativeMargin() public {
        (uint256 id, uint128 amount) = _zeroMarginPartial();
        perp.setPositionMargin(id, perp.positions(id).margin - 1);
        vm.expectRevert(Errors.NegativeMargin.selector);
        vm.prank(users.liquidator);
        perp.liquidateTaker(id, users.liquidationFeeRecipient, amount);
    }

    function test_liquidateTaker_Reverts_HealthNotImproved_NominalFeeDeadZone() public {
        uint256 victimId = _openAtHealth(0.002e6, true);
        uint256 health = _healthE6(victimId);
        assertGt(health, 0);
        assertLt(health, PRODUCTION_LIQ_FEE, "below the 0.5% liquidation fee");

        uint128 size = fullTakerAmount(victimId);
        vm.expectRevert(Errors.HealthNotImproved.selector);
        vm.prank(users.liquidator);
        perp.liquidateTaker(victimId, users.liquidationFeeRecipient, size / 100);
    }

    function test_liquidateTaker_Reverts_HealthNotImproved() public {
        moveIndexAndSettle(perp, INITIAL_INDEX * 11 / 20, 1 days);

        uint128 fullAmount = fullTakerAmount(posIds.taker1);

        vm.expectRevert(Errors.HealthNotImproved.selector);
        vm.prank(users.liquidator);
        perp.liquidateTaker(posIds.taker1, users.liquidationFeeRecipient, 1);

        vm.prank(users.liquidator);
        perp.liquidateTaker(posIds.taker1, users.liquidationFeeRecipient, fullAmount);

        Position memory taker1PosAfter = perp.positions(posIds.taker1);
        assertEq(taker1PosAfter, Position(toBalanceDelta(0, 0), 0, 0));
        assertEq(perp.positionOwner(posIds.taker1), address(0));
    }

    // Happy paths

    function test_liquidateTaker_SmallSliceIneligibleWhenFullSizeIsEligible() public {
        SettableMarginRatios ratios = installSettableMarginRatios();
        PositionPreview memory preview = perp.previewPosition(posIds.taker1);
        uint24 fullSizeHealth =
            uint24(uint256(preview.equity - int256(preview.nominalLiqFee)).fullMulDiv(E6, preview.value));
        ratios.setTakerMarginRatios(fullSizeHealth + 2, fullSizeHealth + 1, 1);
        assertTrue(perp.previewPosition(posIds.taker1).liquidatable);
        uint128 amount = fullTakerAmount(posIds.taker1);

        vm.expectRevert(Errors.NotLiquidatable.selector);
        vm.prank(users.liquidator);
        perp.liquidateTaker(posIds.taker1, users.liquidationFeeRecipient, 1);

        vm.prank(users.liquidator);
        perp.liquidateTaker(posIds.taker1, users.liquidationFeeRecipient, amount);
        assertEq(perp.positionOwner(posIds.taker1), address(0));
    }

    function test_liquidateTaker_PartialSucceedsWhenFullCloseExceedsPriceImpact() public {
        IPriceImpact narrowPriceImpact = new NarrowPriceImpact();
        vm.label(address(narrowPriceImpact), "NarrowPriceImpact");
        vm.prank(address(governor));
        perp.setPriceImpactModule(narrowPriceImpact);

        moveIndexAndSettle(perp, INITIAL_INDEX * 11 / 20, 1 days);

        uint128 fullAmount = fullTakerAmount(posIds.taker1);
        vm.expectRevert(Errors.PriceImpactTooHigh.selector);
        vm.prank(users.liquidator);
        perp.liquidateTaker(posIds.taker1, users.liquidationFeeRecipient, fullAmount);

        uint128 partialAmount = fullAmount / 10;
        vm.prank(users.liquidator);
        perp.liquidateTaker(posIds.taker1, users.liquidationFeeRecipient, partialAmount);

        Position memory taker1PosAfter = perp.positions(posIds.taker1);
        assertEq(taker1PosAfter.delta.amount0(), int128(fullAmount - partialAmount));
    }

    function test_liquidateTaker_SplitRewardsCannotIncreaseSystemLoss() public {
        uint256 victimId = _openExecutionInsolventLong();
        PositionPreview memory pv = perp.previewPosition(victimId);
        assertTrue(pv.liquidatable, "victim is liquidatable");
        assertGt(pv.equity, 0, "victim is solvent at the mark");
        uint128 size = fullTakerAmount(victimId);
        uint256 snapshot = vm.snapshotState();

        (uint256 oneShotReward, int256 oneShotLoss) = _liquidateInSlices(victimId, 0, 0);

        vm.revertToState(snapshot);
        // four 5% slices succeed before the freeze
        (uint256 splitReward, int256 splitLoss) = _liquidateInSlices(victimId, size / 20, 4);

        vm.revertToState(snapshot);
        int256 largeNetBefore =
            int256(uint256(perp.feeFund().insurance)) - int256(uint256(perp.solvencyState().badDebt));
        uint256 largeBalanceBefore = USDC.balanceOf(users.liquidationFeeRecipient);
        // A 90% slice of this book reverts HealthNotImproved, so it cannot pay a reward. 20% is one
        // partial as large as the four 5% slices that still improve health.
        vm.prank(users.liquidator);
        perp.liquidateTaker(victimId, users.liquidationFeeRecipient, size / 5);
        uint128 largeRest = fullTakerAmount(victimId);
        vm.prank(users.liquidator);
        perp.liquidateTaker(victimId, users.liquidationFeeRecipient, largeRest);
        assertEq(perp.positionOwner(victimId), address(0), "large path fully liquidated");
        uint256 largeReward = USDC.balanceOf(users.liquidationFeeRecipient) - largeBalanceBefore;
        int256 largeLoss = largeNetBefore
            - (int256(uint256(perp.feeFund().insurance)) - int256(uint256(perp.solvencyState().badDebt)));

        assertEq(oneShotReward, 0, "one-shot close of an execution-insolvent position pays no reward");
        assertEq(splitReward, 0, "close-cost reserve forbids intermediate slice rewards");
        assertEq(largeReward, 0, "a 20% partial of an execution-insolvent position pays no reward");
        assertApproxEqAbs(splitLoss, oneShotLoss, 100, "split path must not mint extra system loss vs one-shot");
        assertApproxEqAbs(largeLoss, oneShotLoss, 100, "20% partial must not mint extra system loss vs one-shot");
    }

    function test_liquidateTaker() public {
        moveIndexAndSettle(perp, INITIAL_INDEX * 14 / 25, 1 days);
        _assertTerminalLiquidation(posIds.taker1, false);
    }

    function test_liquidateTaker_CreatesBadDebt() public {
        moveIndexAndSettle(perp, INITIAL_INDEX / 2, 1 days);
        _assertTerminalLiquidation(posIds.taker1, true);
    }

    function test_liquidateTaker_ShortFull_SettlesAndClearsState() public {
        moveIndexAndSettle(perp, INITIAL_INDEX * 101 / 100, 1 hours);
        installSettableMarginRatios()
            .setTakerMarginRatios(RAISED_TAKER_INIT_RATIO, RAISED_TAKER_LIQ_RATIO, TAKER_BACKSTOP_RATIO);
        assertTrue(perp.previewPosition(posIds.taker2).liquidatable);
        _assertTerminalLiquidation(posIds.taker2, false);
    }

    function test_liquidateTaker_PartialImprovesAtFrozenMark() public {
        moveIndexAndSettle(perp, INITIAL_INDEX * 11 / 20, 4 hours);
        uint256 posId = posIds.taker1;
        LiquidationExpected memory e;
        e.before = perp.positions(posId);
        e.cumls = perp.cumulatives();
        (e.funding, e.utilization, e.reserve) =
            TakerActionExpected.settlement(e.before, perp.takerDetails(posId), e.cumls);
        uint128 amount = fullTakerAmount(posId) / 10;
        e.swap = TakerActionExpected.swap(
            perp, -int256(uint256(amount)), MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, PROTOCOL_FEE
        );
        e.netDelta = e.before.delta + e.swap.delta;
        int256 fold;
        uint128 expectedMargin;
        {
            int256 marginBeforeFold =
                int256(uint256(e.before.margin)) - e.funding - int256(e.utilization) - e.swap.totalFeeAmt;
            int256 keptQuote = int256(e.before.delta.amount1()) * e.netDelta.amount0() / e.before.delta.amount0();
            fold = int256(e.netDelta.amount1()) - keptQuote;
            assertLt(fold, 0, "slice realizes an entry-price loss");
            assertGt(marginBeforeFold + fold, 0, "fixture does not hit the margin cap on folding");
            e.netDelta = toBalanceDelta(e.netDelta.amount0(), int128(keptQuote));
            expectedMargin = uint256(marginBeforeFold + fold).toUint128();
        }
        e.oi = perp.openInterest();
        e.oi.long -= amount;
        e.fundedBefore = perp.fundingState();
        e.inventoryAfter = TakerActionExpected.inventoryAfter(perp, -int256(uint256(amount)));
        e.solvencyBefore = perp.solvencyState();
        e.fundBefore = perp.feeFund();
        e.recipientBefore = USDC.balanceOf(users.liquidationFeeRecipient);
        e.ownerBefore = USDC.balanceOf(users.taker1);
        e.perpBefore = USDC.balanceOf(address(perp));

        e.physical = _physicalAfterSwap(-int256(uint256(amount)));
        (int24 tickBefore,,,) = perp.poolState();
        vm.expectEmit(address(perp));
        emit IPerp.PhysicalCapacityUpdated(e.physical);
        vm.expectEmit(address(perp));
        emit IPerp.TicksCrossed(tickBefore, TakerActionExpected.tickAfter(perp, -int256(uint256(amount))), true);
        vm.expectEmit(address(perp));
        emit IPerp.OpenInterestUpdated(e.oi);
        if (e.reserve != 0) {
            vm.expectEmit(address(perp));
            emit IPerp.UtilizationReserveRealized(posId, e.reserve, 0, e.reserve);
        }
        vm.expectEmit(address(perp));
        emit IPerp.QuoteFolded(posId, fold);
        vm.expectEmit(address(perp));
        emit IPerp.SwapFeesRemovedFromMargin(
            e.swap.feeFundFeeAmt,
            e.solvencyBefore.totalMargin - uint128(e.swap.feeFundFeeAmt)
        );
        if (e.reserve != 0) {
            vm.expectEmit(address(perp));
            emit IPerp.UtilizationReserveRemovedFromMargin(
                e.reserve,
                e.solvencyBefore.totalMargin - uint128(e.swap.feeFundFeeAmt + e.reserve)
            );
        }
        vm.expectEmit(address(perp));
        emit IPerp.TakerAdjusted(
            posId,
            users.taker1,
            0,
            e.swap,
            e.funding,
            e.utilization,
            e.netDelta,
            expectedMargin,
            e.cumls.fundingX96
        );
        vm.expectEmit(address(perp));
        emit IPerp.TakerLiquidated(posId, users.liquidationFeeRecipient, amount, 0);
        vm.expectEmit(address(perp));
        emit IPerp.MarginTransferred(0, e.solvencyBefore.totalMargin - uint128(e.swap.feeFundFeeAmt + e.reserve));
        vm.prank(users.liquidator);
        perp.liquidateTaker(posId, users.liquidationFeeRecipient, amount);

        assertEq(perp.rawPhysicalCapacity(), e.physical);
        Position memory actual = perp.positions(posId);
        assertEq(actual, Position(e.netDelta, expectedMargin, e.cumls.fundingX96));
        assertEq(perp.takerDetails(posId), Taker(e.cumls.longUtilPaymentsX96, e.cumls.longReserveUtilPaymentsX96));
        assertEq(perp.positionOwner(posId), users.taker1);
        assertEq(perp.openInterest(), e.oi);
        FundingState memory expectedFunding = FundingState({
            baseX96: e.fundedBefore.baseX96 - int256(uint256(amount)) * int256(Q96),
            inventoryX96: e.inventoryAfter,
            makerLiquidity: e.fundedBefore.makerLiquidity
        });
        assertEq(perp.fundingState(), expectedFunding);
        assertEq(USDC.balanceOf(users.liquidationFeeRecipient), e.recipientBefore, "close reserve leaves no reward");
        assertEq(USDC.balanceOf(users.taker1), e.ownerBefore, "partial liquidation pays no owner residual");
        assertEq(USDC.balanceOf(address(perp)), e.perpBefore);
        SolvencyState memory expectedSolvency;
        expectedSolvency.totalMargin = (e.solvencyBefore.totalMargin - e.swap.feeFundFeeAmt - e.reserve).toUint128();
        assertEq(perp.solvencyState(), expectedSolvency);
        FeeFund memory expectedFees = FeeFund({
            insurance: (e.fundBefore.insurance + e.swap.insuranceFeeAmt + e.reserve).toUint80(),
            creatorFees: (e.fundBefore.creatorFees + e.swap.creatorFeeAmt).toUint80(),
            protocolFees: (e.fundBefore.protocolFees + e.swap.protocolFeeAmt).toUint80()
        });
        assertEq(perp.feeFund(), expectedFees);
    }

    function test_liquidateTaker_LiquidationFeeUsesPreActionMarkPrice() public {
        IPricing spotIndexPricing = new SpotIndexPricing();
        vm.label(address(spotIndexPricing), "SpotIndexPricing");
        vm.prank(address(governor));
        perp.setPricingModule(spotIndexPricing);

        moveIndexAndSettle(perp, INITIAL_INDEX * 14 / 25, 1 days);

        uint128 perpAmount = fullTakerAmount(posIds.taker1);
        (,, uint256 preAmmPrice,) = perp.poolState();
        (uint256 index,) = modules.beacon.index();
        uint256 preActionMark = spotIndexPricing.fairPrice(preAmmPrice, index, 0, 0);
        uint256 expectedLiqFee =
            uint256(perpAmount).fullMulDiv(preActionMark, Q96).fullMulDiv(modules.fees.liqFee(), E6);

        uint256 recipientBefore = USDC.balanceOf(users.liquidationFeeRecipient);
        vm.expectEmit(address(perp));
        emit IPerp.TakerLiquidated(posIds.taker1, users.liquidationFeeRecipient, perpAmount, expectedLiqFee);
        vm.prank(users.liquidator);
        perp.liquidateTaker(posIds.taker1, users.liquidationFeeRecipient, perpAmount);

        (,, uint256 postAmmPrice,) = perp.poolState();
        assertLt(postAmmPrice, preAmmPrice);
        uint256 paid = USDC.balanceOf(users.liquidationFeeRecipient) - recipientBefore;
        assertEq(paid, expectedLiqFee, "sufficient leftover equity pays the pre-action-mark nominal");
    }

    function test_liquidateTaker_IncludesLiquidationFeeInEligibility() public {
        IPerpMock highLiqFeePerp = createPerpWithLiqFee(1e6);

        openMaker(highLiqFeePerp, maker1Params());
        openMaker(highLiqFeePerp, maker2Params());
        uint256 highLiqFeeTakerPosId = openTaker(highLiqFeePerp, taker1Params());

        PositionPreview memory before = highLiqFeePerp.previewPosition(highLiqFeeTakerPosId);
        assertTrue(before.liquidatable);
        assertGt(before.equity, 0);
        assertLt(before.payableLiqFee, before.nominalLiqFee, "pre-action equity is below nominal");

        uint256 recipientBefore = USDC.balanceOf(users.liquidationFeeRecipient);
        uint256 ownerBefore = USDC.balanceOf(users.taker1);
        uint128 badDebtBefore = highLiqFeePerp.solvencyState().badDebt;
        uint80 insuranceBefore = highLiqFeePerp.feeFund().insurance;

        uint128 perpAmount = fullTakerAmount(highLiqFeePerp, highLiqFeeTakerPosId);
        SwapResult memory expected = TakerActionExpected.swap(
            highLiqFeePerp,
            -int256(uint256(perpAmount)),
            MAKER_1_TICK_LOWER,
            MAKER_1_TICK_UPPER,
            PROTOCOL_FEE,
            C_FEE,
            INS_FEE,
            LP_FEE
        );
        BalanceDelta residual = highLiqFeePerp.positions(highLiqFeeTakerPosId).delta + expected.delta;
        uint256 reward = uint256(before.settledMargin - expected.totalFeeAmt + residual.amount1());
        uint128 total = highLiqFeePerp.solvencyState().totalMargin;
        vm.expectEmit(address(highLiqFeePerp));
        emit IPerp.TakerLiquidated(highLiqFeeTakerPosId, users.liquidationFeeRecipient, perpAmount, reward);
        vm.prank(users.liquidator);
        highLiqFeePerp.liquidateTaker(highLiqFeeTakerPosId, users.liquidationFeeRecipient, perpAmount);

        uint256 paid = USDC.balanceOf(users.liquidationFeeRecipient) - recipientBefore;
        assertEq(USDC.balanceOf(users.taker1), ownerBefore, "leftover equity went to the fee, not the owner");
        SolvencyState memory expectedSolvency = SolvencyState({
            badDebt: badDebtBefore,
            totalMargin: (total - reward - expected.feeFundFeeAmt).toUint128()
        });
        assertEq(highLiqFeePerp.solvencyState(), expectedSolvency, "reward did not mint bad debt");
        assertEq(paid, reward);
        assertEq(highLiqFeePerp.feeFund().insurance, insuranceBefore + expected.insuranceFeeAmt);
        assertEq(highLiqFeePerp.positionOwner(highLiqFeeTakerPosId), address(0));
    }

    function test_liquidateTaker_ExistingBadDebtHaircutsFundedReward() public {
        IPerp highLiqFeePerp = createPerpWithLiqFee(1e6);
        openMaker(highLiqFeePerp, maker1Params());
        openMaker(highLiqFeePerp, maker2Params());

        uint256 thinId = openTaker(highLiqFeePerp, taker1Params());

        moveIndexAndSettle(highLiqFeePerp, INITIAL_INDEX / 2, 1 days);

        uint128 thinAmount = fullTakerAmount(highLiqFeePerp, thinId);
        vm.prank(users.liquidator);
        highLiqFeePerp.liquidateTaker(thinId, users.liquidationFeeRecipient, thinAmount);
        uint128 badDebt = highLiqFeePerp.solvencyState().badDebt;
        assertGt(badDebt, 0, "seed bad debt");

        updateBeacon(INITIAL_INDEX);
        highLiqFeePerp.touch();

        WidePriceImpact wide = new WidePriceImpact();
        vm.label(address(wide), "WidePriceImpact");
        vm.prank(address(governor));
        highLiqFeePerp.setPriceImpactModule(wide);

        uint256 solventId = openTaker(highLiqFeePerp, taker1Params());
        PositionPreview memory before = highLiqFeePerp.previewPosition(solventId);
        assertTrue(before.liquidatable);
        assertGt(before.payableLiqFee, 0);

        uint256 recipientBefore = USDC.balanceOf(users.liquidationFeeRecipient);
        uint128 solventAmount = fullTakerAmount(highLiqFeePerp, solventId);
        RewardHaircut memory e = _rewardHaircut(highLiqFeePerp, solventId);
        vm.expectEmit(address(highLiqFeePerp));
        emit IPerp.TakerLiquidated(solventId, users.liquidationFeeRecipient, solventAmount, e.fee);
        vm.expectEmit(address(highLiqFeePerp));
        emit IPerp.LossSocialized(e.fee, e.haircut, uint128(e.debt));
        vm.prank(users.liquidator);
        highLiqFeePerp.liquidateTaker(solventId, users.liquidationFeeRecipient, solventAmount);
        assertEq(USDC.balanceOf(users.liquidationFeeRecipient) - recipientBefore, e.fee - e.haircut);
        SolvencyState memory expectedSolvency =
            SolvencyState({ badDebt: e.debt.toUint128(), totalMargin: e.total.toUint128() });
        assertEq(highLiqFeePerp.solvencyState(), expectedSolvency);
    }

    function test_liquidateTaker_PartialAboveCloseReservePaysNominal() public {
        uint256 victimId = _openAtHealth(0.04e6, true);
        uint256 health = _healthE6(victimId);
        assertGt(health, 0.038e6, "above the long close reserve");
        assertLt(health, 0.07e6, "still liquidatable");

        uint128 slice = fullTakerAmount(victimId) / 10;
        PositionPreview memory before = perp.previewPosition(victimId);
        uint256 nominal = uint256(slice).fullMulDiv(before.markPrice, Q96).fullMulDiv(perp.modules().fees.liqFee(), E6);
        uint256 recipientBefore = USDC.balanceOf(users.liquidationFeeRecipient);

        vm.prank(users.liquidator);
        perp.liquidateTaker(victimId, users.liquidationFeeRecipient, slice);

        uint256 paid = USDC.balanceOf(users.liquidationFeeRecipient) - recipientBefore;
        assertEq(paid, nominal, "cap does not bind above the close reserve");

        PositionPreview memory post = perp.previewPosition(victimId);
        uint256 reserve = _closeReserve(post.markPrice, fullTakerAmount(victimId), post.value, true);
        assertGe(post.equity, reserve.toInt256(), "remainder still covers its close");
    }

    function test_liquidateTaker_LongPartial_PaysOnlyEquityAboveCloseReserve() public {
        _assertPartialRewardCappedByReserve(true);
    }

    function test_liquidateTaker_ShortPartial_PaysOnlyEquityAboveCloseReserve() public {
        _assertPartialRewardCappedByReserve(false);
    }

    function _assertPartialRewardCappedByReserve(bool long) internal {
        uint256 victimId = _openAtHealth(0.03e6, long);
        PositionPreview memory before = perp.previewPosition(victimId);
        uint128 size = fullTakerAmount(victimId);
        uint128 slice = size / 10;
        uint256 nominal = uint256(slice).fullMulDiv(before.markPrice, Q96).fullMulDiv(perp.modules().fees.liqFee(), E6);
        uint256 recipientBefore = USDC.balanceOf(users.liquidationFeeRecipient);

        // dry run: the slice pays nothing, and its remainder sizes the deposit that leaves half the nominal payable
        uint256 snapshot = vm.snapshotState();
        vm.prank(users.liquidator);
        perp.liquidateTaker(victimId, users.liquidationFeeRecipient, slice);
        assertEq(USDC.balanceOf(users.liquidationFeeRecipient), recipientBefore, "initial slice pays zero");
        (uint256 reserve, int256 equity) = _reserveAndEquity(victimId, before.markPrice, size - slice, long);
        uint256 wantedFee = nominal / 2;
        int256 deposit = int256(reserve + wantedFee) - equity;
        assertGt(deposit, 0);
        vm.revertToState(snapshot);

        vm.prank(long ? users.taker1 : users.taker2);
        perp.adjustTaker(takerMarginParams(victimId, int128(deposit)));
        vm.expectEmit(address(perp));
        emit IPerp.TakerLiquidated(victimId, users.liquidationFeeRecipient, slice, wantedFee);
        vm.prank(users.liquidator);
        perp.liquidateTaker(victimId, users.liquidationFeeRecipient, slice);

        uint256 paid = USDC.balanceOf(users.liquidationFeeRecipient) - recipientBefore;
        assertEq(paid, wantedFee, "only collateral above the remainder reserve is payable");
        assertGt(paid, 0);
        assertLt(paid, nominal);
        Position memory remainder = perp.positions(victimId);
        (, int256 pnl) = perp.valPnl(remainder.delta, before.markPrice);
        assertEq(int256(uint256(remainder.margin)) + pnl, int256(reserve));
    }

    function test_liquidateTaker_NegativeEquityPartialStillReducesExposure() public {
        uint256 victimId = _openProductionTaker(true);
        Position memory opened = perp.positions(victimId);
        uint256 entryCost = uint256(uint128(-opened.delta.amount1()));
        uint256 size = uint256(uint128(opened.delta.amount0()));
        updateBeacon((entryCost - uint256(opened.margin) - 1e6).fullMulDiv(Q96, size));
        _movePoolToward(uint160(perp.previewPosition(victimId).markPrice.mulSqrt(Q96)));

        PositionPreview memory atMark = perp.previewPosition(victimId);
        assertLt(atMark.equity, 0, "underwater at the mark");
        (, uint256 sqrtMax) = perp.modules().priceImpact.sqrtPriceBounds(0, 0, 0, 0, atMark.markPrice);
        (, uint160 sqrtMark,,) = perp.poolState();
        uint128 slice = uint128(size / 5);
        uint256 nominal = uint256(slice).fullMulDiv(atMark.markPrice, Q96).fullMulDiv(perp.modules().fees.liqFee(), E6);
        // a quarter of the way from the mark to the band's upper edge, the slice sells mildly above the mark
        _movePoolToward(uint160(uint256(sqrtMark) + (sqrtMax - sqrtMark) / 4));
        PositionPreview memory before = perp.previewPosition(victimId);
        uint256 recipientBefore = USDC.balanceOf(users.liquidationFeeRecipient);
        vm.prank(users.liquidator);
        perp.liquidateTaker(victimId, users.liquidationFeeRecipient, slice);

        assertEq(USDC.balanceOf(users.liquidationFeeRecipient), recipientBefore, "negative equity pays no fee");
        PositionPreview memory post = perp.previewPosition(victimId);
        assertLt(post.equity, 0, "the remainder stays underwater");
        assertTrue(
            perp.healthImproved(before.equity, before.value, post.equity, post.value),
            "equity-capped score allows the partial"
        );
        assertFalse(
            perp.healthImproved(before.equity, before.value, post.equity - nominal.toInt256(), post.value),
            "raw nominal score rejects it"
        );
        assertEq(
            perp.positions(victimId).delta.amount0(),
            opened.delta.amount0() - int128(slice),
            "exposure fell by the slice"
        );
    }

    /// @dev Moved to the adverse edge of the price-impact band, a full close sells down to it and costs the owner no
    /// more than the close reserve held back from the liquidation fee.
    function test_liquidateTaker_AdverseEdgeCloseCostsAtMostTheReserve() public {
        uint256 victimId = _openAtHealth(0.04e6, true);
        uint128 size = fullTakerAmount(victimId);
        PositionPreview memory preview = perp.previewPosition(victimId);
        (uint256 sqrtMin,) = perp.modules().priceImpact.sqrtPriceBounds(0, 0, 0, 0, preview.markPrice);
        (, uint160 sqrtPrice,, uint128 liquidity) = perp.poolState();
        uint160 sqrtStart = _sqrtStartForSell(uint160(sqrtMin), sqrtPrice, liquidity, size);
        _movePoolToward(sqrtStart);

        preview = perp.previewPosition(victimId);
        uint256 reserve = _closeReserve(preview.markPrice, size, preview.value, true);
        uint256 ownerBefore = USDC.balanceOf(users.taker1);
        uint256 recipientBefore = USDC.balanceOf(users.liquidationFeeRecipient);
        int256 equityBefore = preview.equity;
        assertGt(equityBefore, 0, "close starts with mark equity");

        vm.prank(users.liquidator);
        perp.liquidateTaker(victimId, users.liquidationFeeRecipient, size);

        (, uint160 sqrtEnd,,) = perp.poolState();
        assertLt(uint256(sqrtEnd), uint256(sqrtStart), "sell walked down");
        if (sqrtEnd > uint160(sqrtMin)) {
            assertLt((uint256(sqrtEnd) - sqrtMin) * E6 / sqrtMin, 1000, "finished near the adverse edge");
        }
        uint256 received = (USDC.balanceOf(users.taker1) - ownerBefore)
            + (USDC.balanceOf(users.liquidationFeeRecipient) - recipientBefore);
        assertLt(received, uint256(equityBefore), "the close consumed equity");
        uint256 cost = uint256(equityBefore) - received;
        assertLe(cost, reserve, "adverse fill stays inside the close reserve");
    }

    function test_liquidateTaker_PartialAcceptsZeroMargin() public {
        (uint256 id, uint128 amount) = _zeroMarginPartial();
        _assertPartialNoFold(id, amount);
        assertEq(perp.positions(id).margin, 0);
    }

    function test_liquidateTaker_PartialAboveEntryDoesNotFoldGain() public {
        _pushPriceAboveTaker1Entry();
        SettableFunding fixedFunding = new SettableFunding();
        vm.label(address(fixedFunding), "SettableFunding");
        fixedFunding.setRate(2e19);
        FlatFees noReward = new FlatFees(C_FEE, INS_FEE, LP_FEE, 0, 0, 0);
        vm.label(address(noReward), "NoRewardFees");
        vm.prank(address(governor));
        perp.setFundingModule(fixedFunding);
        vm.prank(address(governor));
        perp.setFeesModule(noReward);
        skip(1 days);
        perp.touch();
        installSettableMarginRatios()
            .setTakerMarginRatios(RAISED_TAKER_INIT_RATIO, RAISED_TAKER_LIQ_RATIO, TAKER_BACKSTOP_RATIO);
        assertGt(perp.previewPosition(posIds.taker1).pendingFunding, 0);
        Position memory pos = perp.positions(posIds.taker1);
        SwapResult memory slice = TakerActionExpected.swap(
            perp, -0.04e6, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, PROTOCOL_FEE, C_FEE, INS_FEE, LP_FEE
        );
        int256 entryQuote = int256(pos.delta.amount1()) * 0.04e6 / pos.delta.amount0();
        assertGt(entryQuote + slice.delta.amount1(), 0, "the removed slice realizes a gain");
        _assertPartialNoFold(posIds.taker1, 0.04e6);
    }

    // Helpers

    /// @dev Fully liquidates a default taker that the default market's maker 1 range fills, asserting every event,
    /// ledger and balance; `insolvent` selects the bad-debt branch over the reward and owner payout.
    function _assertTerminalLiquidation(uint256 posId, bool insolvent) internal {
        address holder = perp.positionOwner(posId);
        LiquidationExpected memory e;
        e.before = perp.positions(posId);
        e.cumls = perp.cumulatives();
        (e.funding, e.utilization, e.reserve) =
            TakerActionExpected.settlement(e.before, perp.takerDetails(posId), e.cumls);
        uint128 amount = fullTakerAmount(posId);
        int256 closeDelta = -int256(e.before.delta.amount0());
        e.swap = TakerActionExpected.swap(perp, closeDelta, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, PROTOCOL_FEE);
        e.netDelta = e.before.delta + e.swap.delta;
        assertEq(e.netDelta.amount0(), 0, "fixture fills the terminal close");
        int256 equityBeforeReward = int256(uint256(e.before.margin)) - e.funding - int256(e.utilization)
            - e.swap.totalFeeAmt + e.netDelta.amount1();
        uint256 nominal = uint256(amount)
            .fullMulDiv(perp.previewPosition(posId).markPrice, Q96)
            .fullMulDiv(modules.fees.liqFee(), E6);
        e.reward = insolvent ? 0 : nominal;
        if (insolvent) assertLt(equityBeforeReward, 0);
        else assertGt(equityBeforeReward, int256(e.reward), "fixture pays nominal reward and positive residual");
        e.ownerPayout = insolvent ? 0 : uint256(equityBeforeReward) - e.reward;
        e.fundedBefore = perp.fundingState();
        e.inventoryAfter = TakerActionExpected.inventoryAfter(perp, closeDelta);
        e.solvencyBefore = perp.solvencyState();
        e.fundBefore = perp.feeFund();
        e.insuranceAvailable = e.fundBefore.insurance + e.swap.insuranceFeeAmt + e.reserve;
        e.deficit = insolvent ? uint256(-equityBeforeReward) : 0;
        e.covered = e.deficit.min(e.insuranceAvailable);
        if (insolvent) assertGt(e.deficit, e.insuranceAvailable, "fixture creates uncovered debt");
        e.ownerBefore = USDC.balanceOf(holder);
        e.recipientBefore = USDC.balanceOf(users.liquidationFeeRecipient);
        e.liquidatorBefore = USDC.balanceOf(users.liquidator);
        e.perpBefore = USDC.balanceOf(address(perp));
        e.oi = perp.openInterest();
        if (e.before.delta.amount0() > 0) e.oi.long -= amount;
        else e.oi.short -= amount;

        e.physical = _physicalAfterSwap(closeDelta);
        (int24 tickBefore,,,) = perp.poolState();
        vm.expectEmit(address(perp));
        emit IPerp.PhysicalCapacityUpdated(e.physical);
        vm.expectEmit(address(perp));
        emit IPerp.TicksCrossed(tickBefore, TakerActionExpected.tickAfter(perp, closeDelta), closeDelta < 0);
        vm.expectEmit(address(perp));
        emit IPerp.OpenInterestUpdated(e.oi);
        if (e.reserve != 0) {
            vm.expectEmit(address(perp));
            emit IPerp.UtilizationReserveRealized(posId, e.reserve, 0, e.reserve);
        }
        if (insolvent) {
            vm.expectEmit(address(perp));
            emit IPerp.BadDebtAccounted(
                e.deficit,
                e.covered,
                e.insuranceAvailable - e.covered,
                uint128(e.deficit - e.covered)
            );
        }
        uint128 marginAfterFees =
            uint128(uint256(e.solvencyBefore.totalMargin) + e.covered - e.swap.feeFundFeeAmt - e.reserve);
        if (e.swap.feeFundFeeAmt != 0) {
            vm.expectEmit(address(perp));
            emit IPerp.SwapFeesRemovedFromMargin(e.swap.feeFundFeeAmt, marginAfterFees + uint128(e.reserve));
        }
        if (e.reserve != 0) {
            vm.expectEmit(address(perp));
            emit IPerp.UtilizationReserveRemovedFromMargin(e.reserve, marginAfterFees);
        }
        vm.expectEmit(address(perp));
        emit IPerp.MarginTransferred(-(e.ownerPayout).toInt128(), marginAfterFees - uint128(e.ownerPayout));
        vm.expectEmit(address(perp));
        emit IPerp.TakerClosed(posId, holder, 0, e.swap, e.funding, e.utilization, e.netDelta, 0, 0);
        vm.expectEmit(address(perp));
        emit IPerp.TakerLiquidated(posId, users.liquidationFeeRecipient, amount, e.reward);
        vm.expectEmit(address(perp));
        emit IPerp.MarginTransferred(-(e.reward).toInt128(), marginAfterFees - uint128(e.ownerPayout + e.reward));
        vm.expectEmit(address(perp));
        emit IPerp.PositionOwnerUpdated(posId, holder, address(0));
        vm.prank(users.liquidator);
        perp.liquidateTaker(posId, users.liquidationFeeRecipient, amount);

        assertEq(perp.rawPhysicalCapacity(), e.physical);
        assertEq(perp.positions(posId), Position(toBalanceDelta(0, 0), 0, 0));
        assertEq(perp.takerDetails(posId), Taker(0, 0));
        assertEq(perp.positionOwner(posId), address(0));
        assertEq(perp.openInterest(), e.oi);
        FundingState memory expectedFunding = FundingState({
            baseX96: e.fundedBefore.baseX96 + closeDelta * int256(Q96),
            inventoryX96: e.inventoryAfter,
            makerLiquidity: e.fundedBefore.makerLiquidity
        });
        assertEq(perp.fundingState(), expectedFunding);
        assertEq(USDC.balanceOf(holder), e.ownerBefore + e.ownerPayout);
        assertEq(USDC.balanceOf(users.liquidationFeeRecipient), e.recipientBefore + e.reward);
        assertEq(USDC.balanceOf(users.liquidator), e.liquidatorBefore);
        assertEq(USDC.balanceOf(address(perp)), e.perpBefore - e.ownerPayout - e.reward);
        uint256 totalMarginAfterFees = e.solvencyBefore.totalMargin + e.covered - e.swap.feeFundFeeAmt - e.reserve;
        SolvencyState memory expectedSolvency = SolvencyState({
            badDebt: (e.deficit - e.covered).toUint128(),
            totalMargin: (totalMarginAfterFees - e.ownerPayout - e.reward).toUint128()
        });
        assertEq(perp.solvencyState(), expectedSolvency);
        FeeFund memory expectedFees = FeeFund({
            insurance: (e.insuranceAvailable - e.covered).toUint80(),
            creatorFees: (e.fundBefore.creatorFees + e.swap.creatorFeeAmt).toUint80(),
            protocolFees: (e.fundBefore.protocolFees + e.swap.protocolFeeAmt).toUint80()
        });
        assertEq(perp.feeFund(), expectedFees);
    }

    /// @dev Liquidates `amount` of a long on the default market at a gain, so no quote is folded, and asserts every
    /// event, ledger and balance of the partial.
    function _assertPartialNoFold(uint256 id, uint128 amount) internal {
        Position memory pos = perp.positions(id);
        PositionPreview memory pv = perp.previewPosition(id);
        Cumulatives memory cumls = perp.cumulatives();
        SwapResult memory sr = TakerActionExpected.swap(
            perp, -int256(uint256(amount)), MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, PROTOCOL_FEE, C_FEE, INS_FEE, LP_FEE
        );
        pos.delta = pos.delta + sr.delta;
        pos.margin = uint256(pv.settledMargin - sr.totalFeeAmt).toUint128();
        pos.lastCumlFundingX96 = cumls.fundingX96;
        LiquidationExpected memory e;
        e.solvencyBefore = perp.solvencyState();
        e.fundBefore = perp.feeFund();
        e.ownerBefore = USDC.balanceOf(perp.positionOwner(id));
        e.recipientBefore = USDC.balanceOf(users.liquidationFeeRecipient);
        e.perpBefore = USDC.balanceOf(address(perp));
        e.physical = _physicalAfterSwap(-int256(uint256(amount)));
        e.inventoryAfter = TakerActionExpected.inventoryAfter(perp, -int256(uint256(amount)));
        e.fundedBefore = perp.fundingState();
        vm.expectEmit(false, false, false, false, address(perp), 0);
        emit IPerp.QuoteFolded(0, 0);
        vm.expectEmit(address(perp));
        emit IPerp.TakerAdjusted(
            id,
            perp.positionOwner(id),
            0,
            sr,
            pv.pendingFunding,
            pv.pendingUtil,
            pos.delta,
            pos.margin,
            pos.lastCumlFundingX96
        );
        vm.expectEmit(address(perp));
        emit IPerp.TakerLiquidated(id, users.liquidationFeeRecipient, amount, 0);
        expectNoOwnerUpdate(perp);
        vm.prank(users.liquidator);
        perp.liquidateTaker(id, users.liquidationFeeRecipient, amount);
        assertEq(perp.positions(id), pos);
        assertEq(perp.takerDetails(id), Taker(cumls.longUtilPaymentsX96, cumls.longReserveUtilPaymentsX96));
        assertEq(perp.rawPhysicalCapacity(), e.physical);
        assertEq(perp.fundingState().inventoryX96, e.inventoryAfter);
        assertEq(perp.fundingState().baseX96, e.fundedBefore.baseX96 - int256(uint256(amount)) * INT_Q96);
        assertEq(
            perp.solvencyState().totalMargin, e.solvencyBefore.totalMargin - sr.feeFundFeeAmt - pv.pendingReserveUtil
        );
        FeeFund memory expectedFees = FeeFund({
            insurance: (e.fundBefore.insurance + sr.insuranceFeeAmt + pv.pendingReserveUtil).toUint80(),
            creatorFees: (e.fundBefore.creatorFees + sr.creatorFeeAmt).toUint80(),
            protocolFees: (e.fundBefore.protocolFees + sr.protocolFeeAmt).toUint80()
        });
        assertEq(perp.feeFund(), expectedFees);
        assertEq(USDC.balanceOf(perp.positionOwner(id)), e.ownerBefore);
        assertEq(USDC.balanceOf(users.liquidationFeeRecipient), e.recipientBefore);
        assertEq(USDC.balanceOf(address(perp)), e.perpBefore);
    }

    /// @dev Pushes the price above taker1's entry, makes the default takers liquidatable under a fee module that pays
    /// no liquidation reward, and sets taker1's margin so the swap fees of a 10% slice consume its settled margin.
    function _zeroMarginPartial() internal returns (uint256 id, uint128 amount) {
        _pushPriceAboveTaker1Entry();
        installSettableMarginRatios()
            .setTakerMarginRatios(RAISED_TAKER_INIT_RATIO, RAISED_TAKER_LIQ_RATIO, TAKER_BACKSTOP_RATIO);
        FlatFees noReward = new FlatFees(C_FEE, INS_FEE, LP_FEE, 0.01e18, 0.01e18, 0);
        vm.label(address(noReward), "NoRewardFees");
        vm.prank(address(governor));
        perp.setFeesModule(noReward);
        id = posIds.taker1;
        amount = fullTakerAmount(id) / 10;
        SwapResult memory sr = TakerActionExpected.swap(
            perp, -int256(uint256(amount)), MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, PROTOCOL_FEE, C_FEE, INS_FEE, LP_FEE
        );
        int256 settled = perp.previewPosition(id).settledMargin;
        uint128 margin = uint256(int256(uint256(perp.positions(id).margin)) - settled + sr.totalFeeAmt).toUint128();
        perp.setPositionMargin(id, margin);
    }

    /// @dev A second, larger taker1 long buys the price above the entry of `posIds.taker1`, so a slice of that
    /// position closes at a gain and folds no loss into its margin.
    function _pushPriceAboveTaker1Entry() internal {
        openTaker(takerParams(users.taker1, 30e6, 0.8e6));
    }

    function _physicalAfterSwap(int256 amount) internal view returns (PhysicalCapacity memory raw) {
        raw = perp.rawPhysicalCapacity();
        uint256 moved = uint256(amount > 0 ? amount : -amount) << 64;
        if (amount > 0) {
            raw.longCloseX64 += moved;
            raw.shortCloseX64 -= moved;
        } else {
            raw.longCloseX64 -= moved;
            raw.shortCloseX64 += moved;
        }
    }

    function _rewardHaircut(IPerp _perp, uint256 id) internal view returns (RewardHaircut memory e) {
        SolvencyState memory solvency = _perp.solvencyState();
        PositionPreview memory pv = _perp.previewPosition(id);
        Position memory pos = _perp.positions(id);
        SwapResult memory sr = TakerActionExpected.swap(
            _perp,
            -int256(pos.delta.amount0()),
            MAKER_1_TICK_LOWER,
            MAKER_1_TICK_UPPER,
            PROTOCOL_FEE,
            C_FEE,
            INS_FEE,
            LP_FEE
        );
        uint256 nonInsurance = sr.protocolFeeAmt + sr.creatorFeeAmt;
        uint256 swapHaircut = nonInsurance.fullMulDivUp(
                solvency.badDebt, uint256(solvency.totalMargin) + solvency.badDebt
            )
            .min(solvency.badDebt);
        e.debt = solvency.badDebt - swapHaircut;
        uint256 insuranceRepay = sr.insuranceFeeAmt.min(e.debt);
        e.debt -= insuranceRepay;
        uint256 reserveRepay = pv.pendingReserveUtil.min(e.debt);
        e.debt -= reserveRepay;
        e.total = solvency.totalMargin - (nonInsurance - swapHaircut + sr.insuranceFeeAmt - insuranceRepay)
            - (pv.pendingReserveUtil - reserveRepay);
        int256 equity = pv.settledMargin - sr.totalFeeAmt + pos.delta.amount1() + sr.delta.amount1();
        e.fee = perp.capLiqFee(pv.nominalLiqFee, equity);
        assertEq(equity, int256(e.fee), "only the funded fee pays out in this fixture");
        e.haircut = e.fee.fullMulDivUp(e.debt, e.total + e.debt).min(e.debt);
        e.debt -= e.haircut;
        e.total -= e.fee - e.haircut;
    }

    /// @dev Liquidates `partials` slices of `slice`, expects one more to revert HealthNotImproved, then liquidates the
    /// rest. Returns the total reward and the system loss: the drop in insurance net of bad debt.
    function _liquidateInSlices(
        uint256 victimId,
        uint128 slice,
        uint256 partials
    )
        internal
        returns (uint256 reward, int256 systemLoss)
    {
        int256 netBefore = int256(uint256(perp.feeFund().insurance)) - int256(uint256(perp.solvencyState().badDebt));
        uint256 balanceBefore = USDC.balanceOf(users.liquidationFeeRecipient);
        for (uint256 i; i < partials; ++i) {
            vm.prank(users.liquidator);
            perp.liquidateTaker(victimId, users.liquidationFeeRecipient, slice);
        }
        if (partials != 0) {
            vm.expectRevert(Errors.HealthNotImproved.selector);
            vm.prank(users.liquidator);
            perp.liquidateTaker(victimId, users.liquidationFeeRecipient, slice);
        }
        uint128 rest = fullTakerAmount(victimId);
        vm.prank(users.liquidator);
        perp.liquidateTaker(victimId, users.liquidationFeeRecipient, rest);
        assertEq(perp.positionOwner(victimId), address(0), "victim fully liquidated");
        reward = USDC.balanceOf(users.liquidationFeeRecipient) - balanceBefore;
        systemLoss =
            netBefore - (int256(uint256(perp.feeFund().insurance)) - int256(uint256(perp.solvencyState().badDebt)));
    }

    /// @dev The production long with the index and pool at the mark where its equity is 0.85% of its value: solvent at
    /// the mark, but its close costs exceed that equity.
    function _openExecutionInsolventLong() internal returns (uint256 victimId) {
        victimId = _openProductionTaker(true);
        Position memory pos = perp.positions(victimId);
        uint256 entryCost = uint256(uint128(-pos.delta.amount1()));
        uint256 size = uint256(uint128(pos.delta.amount0()));
        uint256 markUsd = (entryCost - pos.margin) * E6 / (size * 9915 / 10_000);
        updateBeacon(markUsd * Q96 / E6);
        _movePoolToward(uint160(perp.previewPosition(victimId).markPrice.mulSqrt(Q96)));
    }

    /// @dev A production taker with the index and pool at the mark where its health is `healthE6`.
    function _openAtHealth(uint256 healthE6, bool long) internal returns (uint256 victimId) {
        victimId = _openProductionTaker(long);
        Position memory pos = perp.positions(victimId);
        uint256 size = fullTakerAmount(victimId);
        uint256 mark;
        if (long) {
            assertGt(pos.delta.amount0(), 0, "long");
            uint256 entryCost = uint256(uint128(-pos.delta.amount1()));
            mark = (entryCost - pos.margin).fullMulDiv(Q96 * E6, size * (E6 - healthE6));
        } else {
            assertLt(pos.delta.amount0(), 0, "short");
            assertGt(pos.delta.amount1(), 0, "short quote");
            uint256 proceeds = uint256(uint128(pos.delta.amount1()));
            mark = (uint256(pos.margin) + proceeds).fullMulDiv(Q96 * E6, size * (E6 + healthE6));
        }
        updateBeacon(mark);
        _movePoolToward(uint160(perp.previewPosition(victimId).markPrice.mulSqrt(Q96)));
    }

    /// @dev Replaces the default market with a production-module one over a deep maker2 book, and opens a 24-perp
    /// taker1 long or taker2 short on it.
    function _openProductionTaker(bool long) internal returns (uint256 victimId) {
        (Modules memory m,) = productionModules(PRODUCTION_MAX_PREMIUM_RATIO, PRODUCTION_PRICE_IMPACT_BOUND);
        perp = createPerp(m);
        deal(USDC, users.maker2, DEEP_BOOK_MARGIN);
        openMaker(
            makerParams(users.maker2, DEEP_BOOK_MARGIN, MAKER_2_TICK_LOWER, MAKER_2_TICK_UPPER, DEEP_BOOK_LIQUIDITY)
        );
        victimId = openTaker(
            takerParams(
                long ? users.taker1 : users.taker2,
                PRODUCTION_TAKER_MARGIN,
                long ? PRODUCTION_TAKER_SIZE : -PRODUCTION_TAKER_SIZE,
                type(uint256).max
            )
        );
    }

    /// @dev Moves the pool toward `sqrtTarget` with one overmargined trade: a taker1 buy up or a taker2 sell down.
    function _movePoolToward(uint160 sqrtTarget) internal {
        (, uint160 sqrtPrice,, uint128 liquidity) = perp.poolState();
        if (sqrtTarget == sqrtPrice || liquidity == 0) return;
        // Selling moves the pool down; buying moves it up. The unsigned delta has no direction.
        uint256 abs0 = SqrtPriceMath.getAmount0Delta(sqrtTarget, sqrtPrice, liquidity, false);
        if (abs0 == 0) return;
        if (sqrtTarget > sqrtPrice) {
            openTaker(takerParams(users.taker1, MOVER_MARGIN, int256(abs0), type(uint256).max));
        } else {
            openTaker(takerParams(users.taker2, MOVER_MARGIN, -int256(abs0), type(uint256).max));
        }
    }

    /// @dev The lowest sqrt price from which selling `size` perps into `liquidity` ends at `sqrtEnd`, capped at
    /// `sqrtHi`.
    function _sqrtStartForSell(
        uint160 sqrtEnd,
        uint160 sqrtHi,
        uint128 liquidity,
        uint256 size
    )
        internal
        pure
        returns (uint160)
    {
        if (SqrtPriceMath.getAmount0Delta(sqrtEnd, sqrtHi, liquidity, false) < size) return sqrtHi;
        uint160 lo = sqrtEnd;
        uint160 hi = sqrtHi;
        for (uint256 i; i < 64; ++i) {
            uint160 mid = uint160((uint256(lo) + uint256(hi)) / 2);
            if (SqrtPriceMath.getAmount0Delta(sqrtEnd, mid, liquidity, false) >= size) hi = mid;
            else lo = mid;
        }
        return hi;
    }

    function _healthE6(uint256 posId) internal view returns (uint256) {
        PositionPreview memory pv = perp.previewPosition(posId);
        if (pv.equity <= 0 || pv.value == 0) return 0;
        return uint256(pv.equity).fullMulDiv(E6, pv.value);
    }

    /// @dev The close reserve of the `perps` left in `victimId` and the position's equity, both at `markPrice`.
    function _reserveAndEquity(
        uint256 victimId,
        uint256 markPrice,
        uint256 perps,
        bool long
    )
        internal
        view
        returns (uint256 reserve, int256 equity)
    {
        Position memory remainder = perp.positions(victimId);
        (uint256 value, int256 pnl) = perp.valPnl(remainder.delta, markPrice);
        reserve = _closeReserve(markPrice, perps, value, long);
        equity = int256(uint256(remainder.margin)) + pnl;
    }

    /// @dev The close reserve of `perps` valued at `valAtMark`: their close cost at the adverse band edge.
    function _closeReserve(
        uint256 markPrice,
        uint256 perps,
        uint256 valAtMark,
        bool long
    )
        internal
        view
        returns (uint256)
    {
        if (perps == 0) return 0;
        Modules memory m = perp.modules();
        (uint256 sqrtMin, uint256 sqrtMax) = m.priceImpact.sqrtPriceBounds(0, 0, 0, 0, markPrice);
        return perp.takerCloseReserve(
            long ? perps.toInt128() : -perps.toInt128(),
            valAtMark,
            sqrtMin,
            sqrtMax,
            m.fees.maxSwapFee() + MAX_PROTOCOL_FEE
        );
    }
}
