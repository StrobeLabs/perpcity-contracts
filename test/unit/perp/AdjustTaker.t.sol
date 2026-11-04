// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { SqrtPriceMath } from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import { BalanceDelta, toBalanceDelta } from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady/src/utils/SafeCastLib.sol";
import { SafeTransferLib } from "solady/src/utils/SafeTransferLib.sol";
import { IPerp } from "src/interfaces/IPerp.sol";
import { E6, MIN_OPENING_MARGIN, Q96, USDC } from "src/libraries/Constants.sol";
import { Errors } from "src/libraries/Errors.sol";
import {
    AdjustTakerParams,
    Cumulatives,
    FeeFund,
    FundingState,
    Modules,
    OpenInterest,
    OpenMakerParams,
    OpenTakerParams,
    PhysicalCapacity,
    Position,
    PositionPreview,
    SolvencyState,
    SwapResult,
    Taker
} from "src/libraries/Structs.sol";
import { Base } from "./../../Base.sol";
import { IPerpMock } from "./../../mocks/IPerpMock.sol";
import { SettableMarginRatios } from "./../../mocks/MarginRatios.sol";
import { TakerActionExpected } from "./../../utils/TakerActionExpected.sol";

contract AdjustTakerTest is Base {
    using SafeCastLib for *;
    using SafeTransferLib for address;
    using FixedPointMathLib for *;

    enum Fold {
        None,
        SliceLoss,
        FillLoss
    }

    struct AdjustmentExpected {
        Cumulatives cumulatives;
        int256 funding;
        uint256 utilization;
        uint256 reserve;
        int256 netMargin;
        uint256 payout;
        OpenInterest oi;
        FundingState fundedBefore;
        int256 inventoryAfter;
        SolvencyState solvencyBefore;
        FeeFund fundBefore;
        uint256 holderBefore;
        uint256 perpBefore;
        PhysicalCapacity physical;
    }

    struct BadDebtAdjustment {
        Position position;
        PositionPreview preview;
        SolvencyState solvency;
        FeeFund fees;
        SwapResult swap;
        uint256 nonInsurance;
        uint256 swapHaircut;
        uint256 insuranceRepay;
        uint256 reserveRepay;
        uint256 reserveCredit;
        uint256 debt;
        uint256 margin;
        uint256 payout;
        uint256 payoutHaircut;
        uint256 wallet;
        uint256 perpBalance;
    }

    struct FlipLeg {
        uint256 nonInsurance;
        uint256 haircut;
        uint256 debtAfterHaircut;
        uint256 debtAfter;
        uint256 protocolCredit;
        uint256 creatorCredit;
        uint256 insuranceCredit;
        uint256 claims;
    }

    struct FlipBadDebt {
        SolvencyState solvency;
        FeeFund fees;
        FlipLeg closeLeg;
        FlipLeg openLeg;
        uint256 marginAfterFees;
        uint256 reserve;
        uint256 reserveRepay;
        uint256 reserveCredit;
    }

    // margin of the first half of the split open: enough for 0.4 perps, not for 0.8
    uint128 internal constant SPLIT_OPEN_MARGIN = 6e6;

    Position internal taker1PosBefore;
    Position internal taker2PosBefore;

    function setUp() public override {
        super.setUp();
        openMaker1();

        openTaker1();
        taker1PosBefore = perp.positions(posIds.taker1);

        openTaker2();
        taker2PosBefore = perp.positions(posIds.taker2);
    }

    // Reverts

    function test_adjustTaker_Reverts_DeadlineExpired() public {
        AdjustTakerParams memory params = takerMarginParams(posIds.taker1, 0);
        params.deadline = 0;
        expectRevert_DeadlineExpired(users.taker1, abi.encodeCall(perp.adjustTaker, (params)));
    }

    function test_adjustTaker_Reverts_PositionDoesNotExist() public {
        // a fully closed position reports nonexistence, not an authorization failure
        int256 closeDelta = -perp.positions(posIds.taker1).delta.amount0();
        vm.prank(users.taker1);
        perp.adjustTaker(adjustTakerParams(posIds.taker1, 0, closeDelta, false, MIN_AMT1_OUT));

        expectRevert_PositionDoesNotExist(
            users.taker1, abi.encodeCall(perp.adjustTaker, (takerMarginParams(posIds.taker1, 0)))
        );
    }

    function test_adjustTaker_Reverts_UnauthorizedCaller() public {
        expectRevert_UnauthorizedCaller(abi.encodeCall(perp.adjustTaker, (takerMarginParams(posIds.taker1, 0))));
    }

    function test_adjustTaker_Reverts_NonTakerPosition() public {
        expectRevert_NonTakerPosition(
            users.maker1, abi.encodeCall(perp.adjustTaker, (takerMarginParams(posIds.maker1, 0)))
        );
    }

    function test_adjustTaker_Reverts_MaxAmtExceeded() public {
        AdjustTakerParams memory adjustTaker1Params = adjustTakerParams(posIds.taker1, 0, 1, false, 0);
        vm.expectRevert(Errors.MaxAmtExceeded.selector);
        vm.prank(users.taker1);
        perp.adjustTaker(adjustTaker1Params);
    }

    function test_adjustTaker_Reverts_MinAmtUnmet() public {
        AdjustTakerParams memory adjustTaker1Params = adjustTakerParams(posIds.taker1, 0, -1, false, type(uint256).max);
        vm.expectRevert(Errors.MinAmtUnmet.selector);
        vm.prank(users.taker1);
        perp.adjustTaker(adjustTaker1Params);
    }

    function test_adjustTaker_Reverts_MarginTooLow() public {
        AdjustTakerParams memory adjustTaker1Params =
            takerMarginParams(posIds.taker1, MIN_OPENING_MARGIN.toInt128() - taker1PosBefore.margin.toInt128() - 1);
        vm.expectRevert(Errors.MarginTooLow.selector);
        vm.prank(users.taker1);
        perp.adjustTaker(adjustTaker1Params);
    }

    /// @dev With consistent capacity accounting, the pre-swap utilization check binds at least as
    /// tightly as pool liquidity (fillable - headroom == oi.short for pure taker flows), so
    /// reaching InsufficientLiquidityToFill requires stored capacity to overstate fillable
    /// liquidity. The wedge: a maker removing liquidity while price sits below their open price
    /// removes more fillable amount0 than prorated capacity, leaving cap.long > fillable.
    function test_adjustTaker_Reverts_InsufficientLiquidityToFill() public {
        (, uint128 above) = perp.physicalCloseCapacity();
        AdjustTakerParams memory p = adjustTakerParams(posIds.taker1, 0, int256(uint256(above)) + 1);
        vm.expectRevert(Errors.InsufficientLiquidityToFill.selector);
        vm.prank(users.taker1);
        perp.adjustTaker(p);
    }

    function test_adjustTaker_Reverts_PriceImpactTooHigh() public {
        // a large wide-range maker keeps capacity headroom far above the price-impact threshold,
        // so the delta below passes the pre-swap utilization check yet breaks the 10% bound
        OpenMakerParams memory deepMakerParams = maker2Params();
        deepMakerParams.liquidity = DEEP_MAKER_LIQUIDITY;
        deepMakerParams.margin = DEEP_MAKER_MARGIN;
        openMaker(deepMakerParams);

        AdjustTakerParams memory adjustTaker1Params = adjustTakerParams(posIds.taker1, 0, 3e6, false, MAX_AMT1_IN);
        vm.expectRevert(Errors.PriceImpactTooHigh.selector);
        vm.prank(users.taker1);
        perp.adjustTaker(adjustTaker1Params);
    }

    function test_adjustTaker_Reverts_NegativeMargin() public {
        updateBeacon(INITIAL_INDEX * 17 / 20);
        perp.touch();

        // Allow EMAs to update
        skip(1 hours);
        perp.touch();

        skip(2 weeks); // taker pays funding over time

        AdjustTakerParams memory adjustTaker1Params = adjustTakerParams(posIds.taker1, 0, 0.01e6, false, MAX_AMT1_IN);

        vm.expectRevert(Errors.NegativeMargin.selector);
        vm.prank(users.taker1);
        perp.adjustTaker(adjustTaker1Params);
    }

    // A full close skips active-position health checks, but still requires nonnegative final equity.
    function test_adjustTaker_Reverts_NegativeEquityOnFullClose() public {
        IPerp widePerp = createWidePerp();
        openMaker(widePerp, maker1Params());
        uint256 posId = openTaker(widePerp, taker1Params());

        updateBeacon(INITIAL_INDEX * 1 / 2);
        widePerp.touch();

        // Allow EMAs to update
        skip(1 hours);
        widePerp.touch();

        skip(2 weeks); // taker pays funding over time
        assertLt(widePerp.previewPosition(posId).settledMargin, 0);

        AdjustTakerParams memory adjustTaker1Params =
            adjustTakerParams(posId, 0, -TAKER_1_PERP_DELTA, false, MIN_AMT1_OUT);

        vm.expectRevert(Errors.NegativeEquity.selector);
        vm.prank(users.taker1);
        widePerp.adjustTaker(adjustTaker1Params);
    }

    function test_adjustTaker_Reverts_MarginTooLow_WhenClosingAlsoWithdrawsBelowMinimum() public {
        int128 withdrawal = int128(taker1PosBefore.margin - MIN_OPENING_MARGIN + 1);
        vm.expectRevert(Errors.MarginTooLow.selector);
        vm.prank(users.taker1);
        perp.adjustTaker(adjustTakerParams(posIds.taker1, -withdrawal, -taker1PosBefore.delta.amount0()));
    }

    function test_adjustTaker_Reverts_MarginRatioTooLow_WhenSplitOpenReusesEarlierBasis() public {
        // the index doubles under the first half, giving it ~20 USDC of favorable basis; excluding only
        // the basis created by the current call would let it become "existing PnL" and fund the second
        // half, admitting on 6 USDC what a single 0.8-perp open rejects
        perp = createPerp(modules);
        openMaker1();
        updateBeacon(INITIAL_INDEX * 2);

        OpenTakerParams memory params = taker1Params();
        params.margin = SPLIT_OPEN_MARGIN;
        uint256 posId = openTaker(params);

        PositionPreview memory pv = perp.previewPosition(posId);
        assertGt(pv.unrealizedPnl, 0, "first call carries favorable basis");
        assertTrue(pv.meetsInitialMargin, "cash alone covers the half-size position");

        AdjustTakerParams memory increase = adjustTakerParams(posId, 0, TAKER_1_PERP_DELTA);
        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        vm.prank(users.taker1);
        perp.adjustTaker(increase);
    }

    function test_adjustTaker_Reverts_UnrealizedLossCountsAgainstAdmission() public {
        SettableMarginRatios settableRatios = installSettableMarginRatios();

        // the index drops 20%: cash alone is ~54% of value but cash plus the ~2 USDC loss is
        // ~43%; a live initial ratio of 48% sits between them, so losses must be what rejects
        uint24 liveInitRatio = 0.48e6;
        updateBeacon(INITIAL_INDEX * 8 / 10);
        settableRatios.setTakerMarginRatios(liveInitRatio, TAKER_LIQ_RATIO, TAKER_BACKSTOP_RATIO);
        PositionPreview memory pv = perp.previewPosition(posIds.taker1);
        assertLt(pv.unrealizedPnl, 0);
        assertTrue(
            perp.isHealthy(pv.settledMargin, pv.value, liveInitRatio), "cash alone clears the live initial ratio"
        );
        assertFalse(pv.meetsInitialMargin, "the loss pulls admission equity below it");

        // a withdrawal is the swap-free admission path (an increase here would move the AMM away
        // from the lowered mark and trip price impact first); cash after it still clears 48%,
        // cash plus the loss does not
        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        vm.prank(users.taker1);
        perp.adjustTaker(takerMarginParams(posIds.taker1, -0.5e6));
    }

    function test_adjustTaker_Reverts_MarginRatioTooLow_WhenReductionWorsensHealth() public {
        SettableMarginRatios ratios = installSettableMarginRatios();
        ratios.setTakerMarginRatios(RAISED_TAKER_INIT_RATIO, TAKER_LIQ_RATIO, TAKER_BACKSTOP_RATIO);
        PositionPreview memory pv = perp.previewPosition(posIds.taker1);
        assertLt(pv.unrealizedPnl, 0);
        perp.setPositionMargin(posIds.taker1, uint256(-pv.unrealizedPnl).toUint128() + 1000);
        pv = perp.previewPosition(posIds.taker1);
        assertGt(pv.equity, 0);
        assertFalse(pv.meetsInitialMargin);
        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        vm.prank(users.taker1);
        perp.adjustTaker(adjustTakerParams(posIds.taker1, 0, -0.01e6));
    }

    function test_adjustTaker_Reverts_SmallerFlipCannotUseRepairException() public {
        SettableMarginRatios ratios = installSettableMarginRatios();
        PositionPreview memory before = perp.previewPosition(posIds.taker1);
        int256 oldSize = perp.positions(posIds.taker1).delta.amount0();
        int256 delta = -oldSize * 7 / 4;
        uint256 snapshot = vm.snapshotState();
        vm.prank(users.taker1);
        perp.adjustTaker(adjustTakerParams(posIds.taker1, 0, delta));
        PositionPreview memory afterFlip = perp.previewPosition(posIds.taker1);
        assertLt(perp.positions(posIds.taker1).delta.amount0(), 0);
        assertLt(perp.positions(posIds.taker1).delta.amount0().abs(), uint256(oldSize));
        assertGe(
            afterFlip.equity * int256(before.value),
            before.equity * int256(afterFlip.value),
            "smaller opposite exposure improves full-equity health"
        );
        int256 admission = afterFlip.settledMargin + (afterFlip.unrealizedPnl < 0 ? afterFlip.unrealizedPnl : int256(0));
        assertGt(admission, 0);
        uint24 liveInitial = uint24(uint256(admission).fullMulDiv(E6, afterFlip.value) + 1);
        vm.revertToState(snapshot);
        ratios.setTakerMarginRatios(liveInitial, TAKER_LIQ_RATIO, TAKER_BACKSTOP_RATIO);
        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        vm.prank(users.taker1);
        perp.adjustTaker(adjustTakerParams(posIds.taker1, 0, delta));
    }

    // Happy paths

    function test_adjustTaker_AddMargin() public {
        settleNonzeroAccrualHistory();
        _assertAdjustment(users.taker1, posIds.taker1, 5e6, 0, Fold.None);
        _assertAdjustment(users.taker2, posIds.taker2, 5e6, 0, Fold.None);
    }

    function test_adjustTaker_RemoveMargin() public {
        _assertAdjustment(users.taker1, posIds.taker1, -1e6, 0, Fold.None);

        assertTrue(perp.previewPosition(posIds.taker1).meetsInitialMargin);
        _assertAdjustment(users.taker1, posIds.taker1, -0.1e6, -0.1e6, Fold.SliceLoss);
        assertTrue(perp.previewPosition(posIds.taker1).meetsInitialMargin);
    }

    function test_adjustTaker_WithdrawalLeavesExactlyMinimumMargin() public {
        int128 withdrawal = int128(MIN_OPENING_MARGIN) - int128(taker1PosBefore.margin);
        _assertAdjustment(users.taker1, posIds.taker1, withdrawal, 0, Fold.None);
        assertEq(perp.positions(posIds.taker1).margin, MIN_OPENING_MARGIN);
    }

    function test_adjustTaker_BuyPerps() public {
        // The long increases; the profitable short realizes a gain, which stays in its quote leg.
        _assertAdjustment(users.taker1, posIds.taker1, 0, 0.01e6, Fold.None);
        _assertAdjustment(users.taker2, posIds.taker2, 0, 0.01e6, Fold.None);
    }

    function test_adjustTaker_SellPerps() public {
        // The long realizes a loss; the short's existing paper gain cannot subsidize a fill below mark.
        _assertAdjustment(users.taker1, posIds.taker1, 0, -0.01e6, Fold.SliceLoss);
        _assertAdjustment(users.taker2, posIds.taker2, 0, -0.01e6, Fold.FillLoss);
    }

    function test_adjustTaker_Close() public {
        settleNonzeroAccrualHistory();
        (,, uint256 ammPrice,) = perp.poolState();
        assertNotEq(perp.previewPosition(posIds.taker1).markPrice, ammPrice);
        _assertAdjustment(users.taker1, posIds.taker1, 0, -taker1PosBefore.delta.amount0(), Fold.None);
        _assertAdjustment(users.taker2, posIds.taker2, 1e6, -taker2PosBefore.delta.amount0(), Fold.None);
    }

    /// @dev Added margin is credited before the swap so creator/protocol socialization uses
    /// `totalMargin + marginDelta + badDebt` as the claim base.
    function test_adjustTaker_WithBadDebt_SocializesAgainstAddedMargin() public {
        _assertBadDebtAdjustment(100e6, false);
    }

    /// @dev Withdrawals stay after fee socialization so they do not shrink this transaction's claim base.
    function test_adjustTaker_WithBadDebt_WithdrawalDoesNotShrinkClaimBase() public {
        _assertBadDebtAdjustment(-1e6, false);
    }

    /// @dev A full close may deposit margin and trade in the same call. The deposit must enter the swap-fee
    /// claim base, while the resulting close payout must still bear the remaining bad-debt haircut.
    function test_adjustTaker_WithBadDebt_DepositAndFullCloseSocializesBothFeesAndPayout() public {
        _assertBadDebtAdjustment(5e6, true);
    }

    /// @dev A flip settles as two trades: the close leg's finalized fee claims leave totalMargin before the open leg
    /// haircuts its creator and protocol fees against it.
    function test_adjustTaker_WithBadDebt_FlipHaircutsOpenLegAfterCloseLegFees() public {
        (IPerpMock highFeePerp, uint256 id,) = createHighFeePerpWithBadDebt();
        int256 closeDelta = -int256(highFeePerp.positions(id).delta.amount0());
        FlipBadDebt memory e;
        e.solvency = highFeePerp.solvencyState();
        e.fees = highFeePerp.feeFund();
        e.reserve = highFeePerp.previewPosition(id).pendingReserveUtil;
        AdjustTakerParams memory params = adjustTakerParams(id, 0, closeDelta);
        params.maxTotalFee = type(uint256).max;

        // The open leg starts from the pool a standalone close leaves.
        SwapResult memory closeSwap = TakerActionExpected.swap(
            highFeePerp,
            closeDelta,
            MAKER_1_TICK_LOWER,
            MAKER_1_TICK_UPPER,
            PROTOCOL_FEE,
            HIGH_CREATOR_FEE,
            INS_FEE,
            LP_FEE
        );
        uint256 snapshot = vm.snapshotState();
        vm.prank(users.taker2);
        highFeePerp.adjustTaker(params);
        SwapResult memory openSwap = TakerActionExpected.swap(
            highFeePerp,
            closeDelta,
            MAKER_1_TICK_LOWER,
            MAKER_1_TICK_UPPER,
            PROTOCOL_FEE,
            HIGH_CREATOR_FEE,
            INS_FEE,
            LP_FEE
        );
        vm.revertToState(snapshot);

        e.closeLeg = _flipLeg(closeSwap, e.solvency.totalMargin, e.solvency.badDebt);
        e.openLeg = _flipLeg(openSwap, e.solvency.totalMargin - e.closeLeg.claims, e.closeLeg.debtAfter);
        assertNotEq(
            e.openLeg.haircut,
            _flipLeg(openSwap, e.solvency.totalMargin, e.closeLeg.debtAfter).haircut,
            "fixture distinguishes the claim base"
        );
        e.marginAfterFees = e.solvency.totalMargin - e.closeLeg.claims - e.openLeg.claims;
        e.reserveRepay = e.reserve.min(e.openLeg.debtAfter);
        e.reserveCredit = e.reserve - e.reserveRepay;

        vm.expectEmit(address(highFeePerp));
        emit IPerp.LossSocialized(e.closeLeg.nonInsurance, e.closeLeg.haircut, uint128(e.closeLeg.debtAfterHaircut));
        vm.expectEmit(address(highFeePerp));
        emit IPerp.SwapFeesRemovedFromMargin(e.closeLeg.claims, uint128(e.solvency.totalMargin - e.closeLeg.claims));
        vm.expectEmit(address(highFeePerp));
        emit IPerp.LossSocialized(e.openLeg.nonInsurance, e.openLeg.haircut, uint128(e.openLeg.debtAfterHaircut));
        vm.expectEmit(address(highFeePerp));
        emit IPerp.SwapFeesRemovedFromMargin(e.openLeg.claims, uint128(e.marginAfterFees));
        if (e.reserve != 0) {
            vm.expectEmit(address(highFeePerp));
            emit IPerp.UtilizationReserveRealized(id, e.reserve, e.reserveRepay, e.reserveCredit);
        }
        if (e.reserveCredit != 0) {
            vm.expectEmit(address(highFeePerp));
            emit IPerp.UtilizationReserveRemovedFromMargin(
                e.reserveCredit,
                uint128(e.marginAfterFees - e.reserveCredit)
            );
        }
        params.perpDelta = 2 * closeDelta;
        vm.prank(users.taker2);
        highFeePerp.adjustTaker(params);

        assertEq(
            highFeePerp.solvencyState(),
            SolvencyState({
                badDebt: (e.openLeg.debtAfter - e.reserveRepay).toUint128(),
                totalMargin: (e.marginAfterFees - e.reserveCredit).toUint128()
            })
        );
        assertEq(
            highFeePerp.feeFund(),
            FeeFund({
                insurance: (e.fees.insurance + e.closeLeg.insuranceCredit + e.openLeg.insuranceCredit + e.reserveCredit)
                .toUint80(),
                creatorFees: (e.fees.creatorFees + e.closeLeg.creatorCredit + e.openLeg.creatorCredit).toUint80(),
                protocolFees: (e.fees.protocolFees + e.closeLeg.protocolCredit + e.openLeg.protocolCredit).toUint80()
            })
        );
    }

    function test_adjustTaker_PartialCloseBelowInitial() public {
        SettableMarginRatios ratios = installSettableMarginRatios();
        ratios.setTakerMarginRatios(RAISED_TAKER_INIT_RATIO, TAKER_LIQ_RATIO, TAKER_BACKSTOP_RATIO);
        _assertAdjustment(users.taker1, posIds.taker1, 0, -0.02e6, Fold.SliceLoss);
        assertFalse(perp.previewPosition(posIds.taker1).meetsInitialMargin);
    }

    function test_adjustTaker_AddMarginBelowInitial() public {
        SettableMarginRatios ratios = installSettableMarginRatios();
        ratios.setTakerMarginRatios(RAISED_TAKER_INIT_RATIO, TAKER_LIQ_RATIO, TAKER_BACKSTOP_RATIO);
        _assertAdjustment(users.taker1, posIds.taker1, 1e6, 0, Fold.None);
        assertFalse(perp.previewPosition(posIds.taker1).meetsInitialMargin);
    }

    // Helpers

    /// @dev Accrual is completed in setup; these checks verify settlement of the stored position and its side.
    // Keep the related settlement cases together in this test helper.
    // solhint-disable-next-line code-complexity
    function _assertAdjustment(
        address holder,
        uint256 posId,
        int128 marginDelta,
        int128 perpDelta,
        Fold fold
    )
        internal
    {
        Position memory before = perp.positions(posId);
        AdjustmentExpected memory e;
        e.cumulatives = perp.cumulatives();
        (e.funding, e.utilization, e.reserve) =
            TakerActionExpected.settlement(before, perp.takerDetails(posId), e.cumulatives);
        assertEq(perp.rates().lastTouch, block.timestamp, "fixture accrues before the action");
        if (fold == Fold.FillLoss) assertEq(perp.previewPosition(posId).markPrice, INITIAL_INDEX);
        SwapResult memory expected =
            TakerActionExpected.swap(perp, perpDelta, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, PROTOCOL_FEE);
        BalanceDelta netDelta = before.delta + expected.delta;
        e.netMargin =
            int256(uint256(before.margin)) - e.funding - int256(e.utilization) + marginDelta - expected.totalFeeAmt;
        int256 folded;
        if (fold == Fold.SliceLoss) {
            // Remaining quote is the retained fraction of the original entry cost, rounded toward zero.
            assertLt(before.delta.amount1(), 0);
            int256 keptQuote = int256(before.delta.amount1()) * netDelta.amount0() / before.delta.amount0();
            folded = int256(netDelta.amount1()) - keptQuote;
            assertLt(folded, 0, "the closed slice realizes a loss");
        } else if (fold == Fold.FillLoss) {
            assertGt(int256(before.delta.amount0()) * 50 + before.delta.amount1(), 0, "old short has a paper gain");
            folded = int256(expected.delta.amount0()) * 50 + expected.delta.amount1();
            assertLt(folded, 0, "new fill has a loss at the frozen mark");
        }
        e.netMargin += folded;
        netDelta = toBalanceDelta(netDelta.amount0(), (int256(netDelta.amount1()) - folded).toInt128());
        bool close = netDelta.amount0() == 0;
        e.payout = close ? uint256(e.netMargin + netDelta.amount1()) : 0;
        e.oi = perp.openInterest();
        if (before.delta.amount0() > 0) e.oi.long = uint128(int128(e.oi.long) + perpDelta);
        else e.oi.short = uint128(int128(e.oi.short) - perpDelta);
        e.fundedBefore = perp.fundingState();
        e.inventoryAfter = TakerActionExpected.inventoryAfter(perp, perpDelta);
        e.solvencyBefore = perp.solvencyState();
        e.fundBefore = perp.feeFund();
        e.holderBefore = USDC.balanceOf(holder);
        e.perpBefore = USDC.balanceOf(address(perp));

        e.physical = perp.rawPhysicalCapacity();
        if (perpDelta != 0) {
            uint256 filledX64 = uint256(perpDelta > 0 ? int256(perpDelta) : -int256(perpDelta)) << 64;
            if (perpDelta > 0) {
                e.physical.longCloseX64 += filledX64;
                e.physical.shortCloseX64 -= filledX64;
            } else {
                e.physical.longCloseX64 -= filledX64;
                e.physical.shortCloseX64 += filledX64;
            }
        }
        if (marginDelta > 0) {
            vm.expectEmit(address(perp));
            emit IPerp.MarginTransferred(marginDelta, e.solvencyBefore.totalMargin + uint128(marginDelta));
        }
        if (perpDelta != 0) {
            (int24 tickBefore,,,) = perp.poolState();
            int24 tickAfter = TakerActionExpected.tickAfter(perp, perpDelta);
            vm.expectEmit(address(perp));
            emit IPerp.PhysicalCapacityUpdated(e.physical);
            if (tickAfter != tickBefore) {
                vm.expectEmit(address(perp));
                emit IPerp.TicksCrossed(tickBefore, tickAfter, perpDelta < 0);
            }
        }
        if (expected.feeFundFeeAmt != 0) {
            vm.expectEmit(address(perp));
            emit IPerp.SwapFeesRemovedFromMargin(
                expected.feeFundFeeAmt,
                _marginTotal(
                    int256(uint256(e.solvencyBefore.totalMargin)) + (marginDelta > 0 ? marginDelta : int128(0))
                        - int256(expected.feeFundFeeAmt)
                )
            );
        } else {
            vm.expectEmit(false, false, false, false, address(perp), 0);
            emit IPerp.SwapFeesRemovedFromMargin(0, 0);
        }
        if (perpDelta != 0) {
            vm.expectEmit(address(perp));
            emit IPerp.OpenInterestUpdated(e.oi);
        } else {
            vm.expectEmit(false, false, false, false, address(perp), 0);
            emit IPerp.OpenInterestUpdated(e.oi);
        }
        if (e.reserve != 0) {
            vm.expectEmit(address(perp));
            emit IPerp.UtilizationReserveRealized(posId, e.reserve, 0, e.reserve);
        }
        if (e.reserve != 0) {
            vm.expectEmit(address(perp));
            emit IPerp.UtilizationReserveRemovedFromMargin(
                e.reserve,
                _marginTotal(
                    int256(uint256(e.solvencyBefore.totalMargin)) + (marginDelta > 0 ? marginDelta : int128(0))
                        - int256(expected.feeFundFeeAmt + e.reserve)
                )
            );
        }
        if (folded != 0) {
            vm.expectEmit(address(perp));
            emit IPerp.QuoteFolded(posId, folded);
        }
        if (marginDelta < 0) {
            vm.expectEmit(address(perp));
            emit IPerp.MarginTransferred(
                marginDelta,
                _marginTotal(
                    int256(uint256(e.solvencyBefore.totalMargin)) + marginDelta
                        - int256(expected.feeFundFeeAmt + e.reserve)
                )
            );
        }
        if (close && e.payout != 0) {
            vm.expectEmit(address(perp));
            emit IPerp.MarginTransferred(
                -(e.payout).toInt128(),
                _marginTotal(
                    int256(uint256(e.solvencyBefore.totalMargin)) + marginDelta
                        - int256(expected.feeFundFeeAmt + e.reserve + e.payout)
                )
            );
        }
        vm.expectEmit(address(perp));
        if (close) {
            emit IPerp.TakerClosed(posId, holder, marginDelta, expected, e.funding, e.utilization, netDelta, 0, 0);
        } else {
            emit IPerp.TakerAdjusted(
                posId,
                holder,
                marginDelta,
                expected,
                e.funding,
                e.utilization,
                netDelta,
                uint256(e.netMargin).toUint128(),
                e.cumulatives.fundingX96
            );
        }
        if (close) {
            vm.expectEmit(address(perp));
            emit IPerp.PositionOwnerUpdated(posId, holder, address(0));
        }
        {
            AdjustTakerParams memory params =
                adjustTakerParams(posId, marginDelta, perpDelta, false, expected.delta.amount1().abs());
            params.maxTotalFee = uint256(expected.totalFeeAmt);
            vm.prank(holder);
            perp.adjustTaker(params);
        }

        assertEq(perp.rawPhysicalCapacity(), e.physical);
        _assertTakerRecord(posId, holder, close, netDelta, e);
        assertEq(perp.openInterest(), e.oi);
        {
            FundingState memory expectedFunding = FundingState({
                baseX96: e.fundedBefore.baseX96 + int256(perpDelta) * int256(Q96),
                inventoryX96: e.inventoryAfter,
                makerLiquidity: e.fundedBefore.makerLiquidity
            });
            assertEq(perp.fundingState(), expectedFunding);
        }
        assertEq(int256(USDC.balanceOf(holder)), int256(e.holderBefore) - marginDelta + int256(e.payout));
        assertEq(int256(USDC.balanceOf(address(perp))), int256(e.perpBefore) + marginDelta - int256(e.payout));
        {
            SolvencyState memory expectedSolvency;
            expectedSolvency.totalMargin = _marginTotal(
                int256(uint256(e.solvencyBefore.totalMargin)) + marginDelta
                    - int256(expected.feeFundFeeAmt + e.reserve + e.payout)
            );
            assertEq(perp.solvencyState(), expectedSolvency);
        }
        FeeFund memory fundAfter = perp.feeFund();
        FeeFund memory expectedFees = FeeFund({
            insurance: (e.fundBefore.insurance + expected.insuranceFeeAmt + e.reserve).toUint80(),
            creatorFees: (e.fundBefore.creatorFees + expected.creatorFeeAmt).toUint80(),
            protocolFees: (e.fundBefore.protocolFees + expected.protocolFeeAmt).toUint80()
        });
        assertEq(fundAfter, expectedFees);
        (,, uint256 priceAfter,) = perp.poolState();
        assertEq(priceAfter, expected.ammPrice);
    }

    /// @dev Asserts the position, owner and taker checkpoints `posId` keeps after the adjustment, or their deletion on
    /// `close`.
    function _assertTakerRecord(
        uint256 posId,
        address holder,
        bool close,
        BalanceDelta netDelta,
        AdjustmentExpected memory e
    )
        internal
        view
    {
        Position memory expectedPosition;
        Taker memory expectedTaker;
        address expectedOwner;
        if (!close) {
            expectedPosition = Position({
                delta: netDelta,
                margin: uint256(e.netMargin).toUint128(),
                lastCumlFundingX96: e.cumulatives.fundingX96
            });
            expectedOwner = holder;
            if (netDelta.amount0() > 0) {
                expectedTaker = Taker({
                    lastUtilPaymentsX96: e.cumulatives.longUtilPaymentsX96,
                    lastReserveUtilPaymentsX96: e.cumulatives.longReserveUtilPaymentsX96
                });
            } else {
                expectedTaker = Taker({
                    lastUtilPaymentsX96: e.cumulatives.shortUtilPaymentsX96,
                    lastReserveUtilPaymentsX96: e.cumulatives.shortReserveUtilPaymentsX96
                });
            }
        }
        assertEq(perp.positions(posId), expectedPosition);
        assertEq(perp.positionOwner(posId), expectedOwner);
        assertEq(perp.takerDetails(posId), expectedTaker);
    }

    function _marginTotal(int256 amount) internal pure returns (uint128) {
        return amount.toUint256().toUint128();
    }

    /// @dev One swap's fee-fund credit in `accrueSwapFees` order: creator and protocol fees take the bad-debt haircut
    /// against `margin`, then the insurance fee repays the remaining debt.
    function _flipLeg(SwapResult memory swap, uint256 margin, uint256 debt) internal pure returns (FlipLeg memory leg) {
        leg.nonInsurance = swap.creatorFeeAmt + swap.protocolFeeAmt;
        leg.haircut = leg.nonInsurance.fullMulDivUp(debt, margin + debt).min(debt);
        leg.debtAfterHaircut = debt - leg.haircut;
        uint256 insuranceRepay = swap.insuranceFeeAmt.min(leg.debtAfterHaircut);
        leg.debtAfter = leg.debtAfterHaircut - insuranceRepay;
        uint256 remaining = leg.nonInsurance - leg.haircut;
        leg.protocolCredit = remaining.fullMulDiv(swap.protocolFeeAmt, leg.nonInsurance);
        leg.creatorCredit = remaining - leg.protocolCredit;
        leg.insuranceCredit = swap.insuranceFeeAmt - insuranceRepay;
        leg.claims = remaining + leg.insuranceCredit;
    }

    // Keep settlement and event expectations for close and resize paths together.
    // solhint-disable-next-line code-complexity
    function _assertBadDebtAdjustment(int128 marginDelta, bool close) internal {
        (IPerpMock highFeePerp, uint256 id,) = createHighFeePerpWithBadDebt();
        BadDebtAdjustment memory e;
        e.position = highFeePerp.positions(id);
        e.preview = highFeePerp.previewPosition(id);
        e.solvency = highFeePerp.solvencyState();
        e.fees = highFeePerp.feeFund();
        e.wallet = USDC.balanceOf(users.taker2);
        e.perpBalance = USDC.balanceOf(address(highFeePerp));
        int256 delta = close ? -int256(e.position.delta.amount0()) : TAKER_2_PERP_DELTA;
        e.swap = TakerActionExpected.swap(
            highFeePerp, delta, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, PROTOCOL_FEE, HIGH_CREATOR_FEE, INS_FEE, LP_FEE
        );
        e.nonInsurance = e.swap.creatorFeeAmt + e.swap.protocolFeeAmt;
        e.margin = e.solvency.totalMargin + (marginDelta > 0 ? uint128(marginDelta) : 0);
        e.swapHaircut =
            e.nonInsurance.fullMulDivUp(e.solvency.badDebt, e.margin + e.solvency.badDebt).min(e.solvency.badDebt);
        uint256 remaining = e.nonInsurance - e.swapHaircut;
        e.debt = e.solvency.badDebt - e.swapHaircut;
        e.insuranceRepay = e.swap.insuranceFeeAmt.min(e.debt);
        e.debt -= e.insuranceRepay;
        e.swap.feeFundFeeAmt = remaining + e.swap.insuranceFeeAmt - e.insuranceRepay;
        e.reserveRepay = e.preview.pendingReserveUtil.min(e.debt);
        e.reserveCredit = e.preview.pendingReserveUtil - e.reserveRepay;
        e.debt -= e.reserveRepay;
        e.margin -= e.swap.feeFundFeeAmt + e.reserveCredit;
        e.position.delta = e.position.delta + e.swap.delta;
        e.position.margin = uint256(e.preview.settledMargin + marginDelta - e.swap.totalFeeAmt).toUint128();
        e.position.lastCumlFundingX96 = highFeePerp.cumulatives().fundingX96;
        if (close) e.payout = uint256(int256(uint256(e.position.margin)) + e.position.delta.amount1());
        else if (marginDelta < 0) e.payout = uint128(-marginDelta);
        if (e.payout != 0) e.payoutHaircut = e.payout.fullMulDivUp(e.debt, e.margin + e.debt).min(e.debt);
        if (marginDelta > 0) {
            vm.expectEmit(address(highFeePerp));
            emit IPerp.MarginTransferred(marginDelta, e.solvency.totalMargin + uint128(marginDelta));
        }
        vm.expectEmit(address(highFeePerp));
        emit IPerp.LossSocialized(e.nonInsurance, e.swapHaircut, e.solvency.badDebt - uint128(e.swapHaircut));
        vm.expectEmit(address(highFeePerp));
        emit IPerp.SwapFeesRemovedFromMargin(e.swap.feeFundFeeAmt, uint128(e.margin + e.reserveCredit));
        if (e.preview.pendingReserveUtil != 0) {
            vm.expectEmit(address(highFeePerp));
            emit IPerp.UtilizationReserveRealized(id, e.preview.pendingReserveUtil, e.reserveRepay, e.reserveCredit);
        }
        if (e.reserveCredit != 0) {
            vm.expectEmit(address(highFeePerp));
            emit IPerp.UtilizationReserveRemovedFromMargin(e.reserveCredit, uint128(e.margin));
        }
        if (e.payout != 0) {
            vm.expectEmit(address(highFeePerp));
            emit IPerp.LossSocialized(e.payout, e.payoutHaircut, uint128(e.debt - e.payoutHaircut));
        }
        vm.expectEmit(address(highFeePerp));
        if (close) {
            emit IPerp.TakerClosed(
                id,
                users.taker2,
                marginDelta,
                e.swap,
                e.preview.pendingFunding,
                e.preview.pendingUtil,
                e.position.delta,
                0,
                0
            );
        } else {
            emit IPerp.TakerAdjusted(
                id,
                users.taker2,
                marginDelta,
                e.swap,
                e.preview.pendingFunding,
                e.preview.pendingUtil,
                e.position.delta,
                e.position.margin,
                e.position.lastCumlFundingX96
            );
        }
        AdjustTakerParams memory params = adjustTakerParams(id, marginDelta, delta);
        params.maxTotalFee = type(uint256).max;
        vm.prank(users.taker2);
        highFeePerp.adjustTaker(params);
        if (close) {
            Position memory empty;
            assertEq(highFeePerp.positions(id), empty);
            assertEq(highFeePerp.positionOwner(id), address(0));
        } else {
            assertEq(highFeePerp.positions(id), e.position);
        }
        SolvencyState memory expectedSolvency = SolvencyState({
            badDebt: (e.debt - e.payoutHaircut).toUint128(),
            totalMargin: (e.margin - e.payout + e.payoutHaircut).toUint128()
        });
        assertEq(highFeePerp.solvencyState(), expectedSolvency);
        uint256 protocolCredit = remaining.fullMulDiv(e.swap.protocolFeeAmt, e.nonInsurance);
        FeeFund memory expectedFees = FeeFund({
            insurance: (e.fees.insurance + e.swap.insuranceFeeAmt - e.insuranceRepay + e.reserveCredit).toUint80(),
            creatorFees: (e.fees.creatorFees + remaining - protocolCredit).toUint80(),
            protocolFees: (e.fees.protocolFees + protocolCredit).toUint80()
        });
        assertEq(highFeePerp.feeFund(), expectedFees);
        uint256 deposit = marginDelta > 0 ? uint128(marginDelta) : 0;
        assertEq(USDC.balanceOf(users.taker2), e.wallet - deposit + e.payout - e.payoutHaircut);
        assertEq(USDC.balanceOf(address(highFeePerp)), e.perpBalance + deposit - e.payout + e.payoutHaircut);
    }
}

contract AdjustTakerRepairTest is Base {
    using FixedPointMathLib for *;

    // maker1's book over the maker 2 range: deep enough for a 24-perp long, beyond the shared wallet endowment
    uint128 internal constant BOOK_MARGIN = 10_000_000e6;
    uint128 internal constant BOOK_LIQUIDITY = 2e10;

    // taker1's 24-perp long, and taker2's margin for the short that drags the pool down to the mark
    uint128 internal constant VICTIM_MARGIN = 150e6;
    int256 internal constant VICTIM_SIZE = 24e6;
    uint128 internal constant DRAGGER_MARGIN = 100_000e6;

    // Reverts

    function test_adjustTaker_Reverts_MarginRatioTooLow_WhenTrimAndWithdrawFromExecutionInsolvent() public {
        uint256 victimId = _openExecutionInsolventVictim();
        uint256 size = uint256(uint128(perp.positions(victimId).delta.amount0()));
        PositionPreview memory pv = perp.previewPosition(victimId);
        assertTrue(pv.liquidatable, "victim is liquidatable");
        assertGt(pv.equity, 0, "victim is solvent at the mark");
        assertFalse(pv.meetsInitialMargin, "victim sits below live initial margin");

        int256 trim = -int256(size / 10);
        // Exact USDC the old repair path extracted on this fixture (0.663613). Larger probes can fail
        // `_healthNotWorse` even under that predicate, so this is the regression needle: it used to
        // succeed and extract collateral from the execution-insolvent position.
        int128 withdrawAttempt = 663_613;
        AdjustTakerParams memory params = adjustTakerParams(victimId, -withdrawAttempt, trim, true);
        params.maxTotalFee = type(uint256).max;
        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        vm.prank(users.taker1);
        perp.adjustTaker(params);
    }

    // Helpers

    /// @dev Deploy-style modules (2% band and clamp, deploy fees, 10/7/4% taker ratios). A 24-perp long is
    /// marked down to ~0.85% health at the mark: solvent there, but below the cost of closing through the pool.
    function _openExecutionInsolventVictim() internal returns (uint256 victimId) {
        (Modules memory m,) = productionModules(PRODUCTION_MAX_PREMIUM_RATIO, PRODUCTION_PRICE_IMPACT_BOUND);
        perp = createPerp(m);

        deal(USDC, users.maker1, BOOK_MARGIN);
        openMaker(makerParams(users.maker1, BOOK_MARGIN, MAKER_2_TICK_LOWER, MAKER_2_TICK_UPPER, BOOK_LIQUIDITY));

        victimId = openTaker(takerParams(users.taker1, VICTIM_MARGIN, VICTIM_SIZE, type(uint256).max));

        Position memory pos = perp.positions(victimId);
        uint256 entryCost = uint256(uint128(-pos.delta.amount1()));
        uint256 size = uint256(uint128(pos.delta.amount0()));
        updateBeacon((entryCost - pos.margin) * Q96 / (size * 9915 / 10_000));

        (, uint160 sqrtPrice,, uint128 liquidity) = perp.poolState();
        uint160 sqrtMark = uint160(perp.previewPosition(victimId).markPrice.mulSqrt(Q96));
        int256 dragDelta = -int256(SqrtPriceMath.getAmount0Delta(sqrtMark, sqrtPrice, liquidity, false));
        openTaker(takerParams(users.taker2, DRAGGER_MARGIN, dragDelta, type(uint256).max));
    }
}
