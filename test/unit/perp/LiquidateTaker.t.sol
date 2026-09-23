// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerp} from "src/interfaces/IPerp.sol";
import {Base} from "../../UnitBase.sol";
import {Perp} from "src/Perp.sol";
import {IPriceImpact} from "src/interfaces/modules/IPriceImpact.sol";
import {IPricing} from "src/interfaces/modules/IPricing.sol";
import {Vm} from "forge-std/Vm.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import "src/libraries/Structs.sol";
import {console2} from "forge-std/console2.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {FlatFees, FlatMarginRatios, WidePriceImpact} from "../../utils/PerpTestModules.sol";

contract NarrowPriceImpact is IPriceImpact {
    using FixedPointMathLib for *;

    uint256 public constant MIN_FACTOR = 0.99e18;
    uint256 public constant MAX_FACTOR = 1.01e18;

    function sqrtPriceBounds(uint256 ammPrice, uint256, uint256, uint256, uint256)
        external
        pure
        returns (uint256 sqrtMin, uint256 sqrtMax)
    {
        sqrtMin = ammPrice.mulWad(MIN_FACTOR).mulSqrt(Q96);
        sqrtMax = ammPrice.mulWad(MAX_FACTOR).mulSqrt(Q96);
    }
}

contract SpotIndexPricing is IPricing {
    function fairPrice(uint256 ammPrice, uint256 index, uint256, uint256) external pure returns (uint256) {
        return FixedPointMathLib.avg(ammPrice, index);
    }
}

contract AmmPricing is IPricing {
    function fairPrice(uint256 ammPrice, uint256, uint256, uint256) external pure returns (uint256) {
        return ammPrice;
    }
}

contract LiquidateTakerTest is Base {
    using SafeTransferLib for address;
    using SafeCastLib for *;
    using FixedPointMathLib for *;

    Perp public perp;
    uint256 public makerPos1Id;
    uint256 public taker1PosId;
    uint256 public taker2PosId;

    function setUp() public override {
        super.setUp();
        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
            )
        );

        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(perp), MAKER_1_MARGIN);
        makerPos1Id = perp.openMaker(maker1Params);
        vm.stopPrank();

        deal(USDC, MAKER_2_OPENER, MAKER_2_MARGIN);
        vm.startPrank(MAKER_2_OPENER);
        USDC.safeApprove(address(perp), MAKER_2_MARGIN);
        perp.openMaker(maker2Params);
        vm.stopPrank();

        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        taker1PosId = perp.openTaker(taker1Params);
        vm.stopPrank();

        deal(USDC, TAKER_2_OPENER, TAKER_2_MARGIN);
        vm.startPrank(TAKER_2_OPENER);
        USDC.safeApprove(address(perp), TAKER_2_MARGIN);
        taker2PosId = perp.openTaker(taker2Params);
        vm.stopPrank();
    }

    function test_liquidateTaker() public {
        uint256 liquidationFeeRecipientBalanceBefore = USDC.balanceOf(LIQUIDATION_FEE_RECIPIENT);

        updateBeacon(INITIAL_INDEX * 14 / 25);
        perp.touch();

        skip(1 hours);
        perp.touch();

        skip(1 days);
        perp.touch();

        uint128 perpAmount = fullTakerAmount(taker1PosId);
        PositionPreview memory before = perp.previewPosition(taker1PosId);
        uint256 expectedLiqFee =
            uint256(perpAmount).fullMulDiv(before.markPrice, Q96).fullMulDiv(modules.fees.liqFee(), E6);

        vm.recordLogs();
        vm.prank(LIQUIDATOR);
        perp.liquidateTaker(taker1PosId, LIQUIDATION_FEE_RECIPIENT, perpAmount);
        uint256 eventFee = _liqFeeFromLogs(address(perp), vm.getRecordedLogs(), IPerp.TakerLiquidated.selector);

        Position memory taker1PosAfter = position(perp, taker1PosId);
        Taker memory taker1After = takerDetails(perp, taker1PosId);
        assertEq(taker1PosAfter.margin, 0);
        assertEq(taker1PosAfter.delta.amount0(), 0);
        assertEq(taker1PosAfter.delta.amount1(), 0);
        assertEq(taker1After.lastLongUtilPaymentsX96, 0);
        assertEq(taker1After.lastShortUtilPaymentsX96, 0);
        uint256 paid = USDC.balanceOf(LIQUIDATION_FEE_RECIPIENT) - liquidationFeeRecipientBalanceBefore;
        assertEq(paid, expectedLiqFee, "sufficient leftover equity pays the nominal fee");
        assertEq(eventFee, paid);
        uint128 badDebtAfter = perp.solvencyState().badDebt;
        assertEq(badDebtAfter, 0);
    }

    function test_liquidateTaker_CreatesBadDebt() public {
        updateBeacon(INITIAL_INDEX * 1 / 2);
        perp.touch();

        skip(1 hours);
        perp.touch();

        skip(1 days);
        perp.touch();

        uint128 perpAmount = fullTakerAmount(taker1PosId);
        uint256 recipientBefore = USDC.balanceOf(LIQUIDATION_FEE_RECIPIENT);

        vm.prank(LIQUIDATOR);
        perp.liquidateTaker(taker1PosId, LIQUIDATION_FEE_RECIPIENT, perpAmount);

        assertGt(perp.solvencyState().badDebt, 0);
        assertEq(USDC.balanceOf(LIQUIDATION_FEE_RECIPIENT), recipientBefore, "underwater close pays no reward");
        assertEq(perp.positionOwner(taker1PosId), address(0));
    }

    /// @dev M-05 regression: while bad debt exists, a surviving taker's swap fees are partly
    /// diverted to repay the debt, so `totalMargin` must be debited only by the portion that
    /// became live fee-fund claims. Pre-fix, the full nominal fee was subtracted unchecked,
    /// draining (and in an impaired market wrapping) the loss-socialization denominator.
    function test_liquidateTaker_M05_SwapFeesWithBadDebtDebitOnlyLiveClaims() public {
        updateBeacon(INITIAL_INDEX * 17 / 20);
        perp.touch();

        skip(1 hours);
        perp.touch();

        skip(4 days); // funding drains the long into bad debt
        perp.touch();

        vm.prank(LIQUIDATOR);
        perp.liquidateTaker(taker1PosId, LIQUIDATION_FEE_RECIPIENT, fullTakerAmount(taker1PosId));

        SolvencyState memory solvencyBefore = perp.solvencyState();
        FeeFund memory feeFundBefore = perp.feeFund();
        assertGt(solvencyBefore.badDebt, 0);

        // taker2 is short and in profit after the crash; partially closing swaps fees
        // through accrueSwapFees while bad debt is outstanding
        uint128 closeAmount = fullTakerAmount(taker2PosId) / 2;
        int256 perpDelta = int256(uint256(closeAmount));
        vm.prank(TAKER_2_HOLDER);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: taker2PosId,
                marginDelta: 0,
                perpDelta: perpDelta,
                amt1Limit: MAX_AMT1_IN,
                maxTotalFee: boundUSwapFee(perpDelta),
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );

        SolvencyState memory solvencyAfter = perp.solvencyState();
        FeeFund memory feeFundAfter = perp.feeFund();
        uint256 liveClaimDelta = (uint256(feeFundAfter.protocolFees) - feeFundBefore.protocolFees)
            + (uint256(feeFundAfter.creatorFees) - feeFundBefore.creatorFees)
            + (uint256(feeFundAfter.insurance) - feeFundBefore.insurance);

        assertLt(solvencyAfter.badDebt, solvencyBefore.badDebt, "swap fees repaid bad debt");
        assertEq(
            solvencyBefore.totalMargin - solvencyAfter.totalMargin,
            liveClaimDelta,
            "margin debited only by live fee-fund claims"
        );
    }

    /// @dev M-06 regression: while bad debt exists, margin withdrawals are paid net of the
    /// socialization haircut, so `totalMargin` must be debited only by the USDC actually paid
    /// out. Pre-fix, the full requested amount was subtracted even though the haircut cash stayed
    /// in the pool, deflating the loss-socialization denominator toward the M-05 underflow state.
    function test_liquidateTaker_M06_WithdrawalWithBadDebtDebitsOnlyPaidAmount() public {
        updateBeacon(INITIAL_INDEX * 1 / 2);
        perp.touch();

        skip(1 hours);
        perp.touch();

        skip(1 days);
        perp.touch();

        vm.prank(LIQUIDATOR);
        perp.liquidateTaker(taker1PosId, LIQUIDATION_FEE_RECIPIENT, fullTakerAmount(taker1PosId));

        SolvencyState memory solvencyBefore = perp.solvencyState();
        assertGt(solvencyBefore.badDebt, 0);
        uint256 holderBalanceBefore = USDC.balanceOf(TAKER_2_HOLDER);
        uint256 reserve = perp.previewPosition(taker2PosId).pendingReserveUtil;

        // taker2 is short and in profit after the crash; withdrawing margin routes a
        // socialized payout through transferMargin while bad debt is outstanding
        uint128 withdrawal = 1e6;
        vm.prank(TAKER_2_HOLDER);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: taker2PosId,
                marginDelta: -int128(withdrawal),
                perpDelta: 0,
                amt1Limit: 0,
                maxTotalFee: 0,
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );

        SolvencyState memory solvencyAfter = perp.solvencyState();
        uint256 received = USDC.balanceOf(TAKER_2_HOLDER) - holderBalanceBefore;

        assertLt(received, withdrawal, "withdrawal was haircut");
        uint256 reserveRepay = reserve.min(solvencyBefore.badDebt);
        assertEq(
            solvencyBefore.badDebt - solvencyAfter.badDebt,
            withdrawal - received + reserveRepay,
            "reserve settlement and haircut extinguished bad debt"
        );
        assertEq(
            solvencyBefore.totalMargin - solvencyAfter.totalMargin,
            received + reserve - reserveRepay,
            "margin debited only by payouts and finalized reserve"
        );
    }

    /// @dev 10% close of an underwater long: health improves at the frozen accrue-time mark even
    /// though the close moves AMM against remaining exposure.
    function test_liquidateTaker_PartialImprovesAtFrozenMark() public {
        updateBeacon(INITIAL_INDEX * 11 / 20);
        perp.touch();

        skip(1 hours);
        perp.touch();

        skip(4 hours); // liquidatable, but still with positive equity to pay the fee from
        perp.touch();

        Position memory taker1PosBefore = position(perp, taker1PosId);
        uint128 perpAmount = fullTakerAmount(taker1PosId) / 10;
        uint256 recipientBefore = USDC.balanceOf(LIQUIDATION_FEE_RECIPIENT);
        PositionPreview memory before = perp.previewPosition(taker1PosId);
        uint256 expectedNominal =
            uint256(perpAmount).fullMulDiv(before.markPrice, Q96).fullMulDiv(modules.fees.liqFee(), E6);

        vm.recordLogs();
        vm.prank(LIQUIDATOR);
        perp.liquidateTaker(taker1PosId, LIQUIDATION_FEE_RECIPIENT, perpAmount);
        uint256 eventFee = _liqFeeFromLogs(address(perp), vm.getRecordedLogs(), IPerp.TakerLiquidated.selector);

        Position memory taker1PosAfter = position(perp, taker1PosId);
        assertEq(taker1PosAfter.delta.amount0(), taker1PosBefore.delta.amount0() - int128(perpAmount));
        assertEq(perp.positionOwner(taker1PosId), TAKER_1_HOLDER);
        uint256 paid = USDC.balanceOf(LIQUIDATION_FEE_RECIPIENT) - recipientBefore;
        assertEq(eventFee, paid);
        assertLe(paid, expectedNominal);
        assertGt(paid, 0);
    }

    function test_liquidateTaker_PartialSucceedsWhenFullCloseExceedsPriceImpact() public {
        IPriceImpact narrowPriceImpact = new NarrowPriceImpact();
        vm.prank(address(marketGovernor));
        perp.setPriceImpactModule(narrowPriceImpact);

        updateBeacon(INITIAL_INDEX * 11 / 20);
        perp.touch();

        skip(1 hours);
        perp.touch();

        skip(1 days);
        perp.touch();

        uint128 fullAmount = fullTakerAmount(taker1PosId);
        vm.expectRevert(Errors.PriceImpactTooHigh.selector);
        vm.prank(LIQUIDATOR);
        perp.liquidateTaker(taker1PosId, LIQUIDATION_FEE_RECIPIENT, fullAmount);

        uint128 partialAmount = fullAmount / 10;
        vm.prank(LIQUIDATOR);
        perp.liquidateTaker(taker1PosId, LIQUIDATION_FEE_RECIPIENT, partialAmount);

        Position memory taker1PosAfter = position(perp, taker1PosId);
        assertEq(taker1PosAfter.delta.amount0(), int128(fullAmount - partialAmount));
    }

    /// @dev A 1-unit close is fee-dominated, so partial health reverts; full close skips that gate.
    function test_skipHealthCheckWhen_FullClose() public {
        updateBeacon(INITIAL_INDEX * 11 / 20);
        perp.touch();

        skip(1 hours);
        perp.touch();

        skip(1 days);
        perp.touch();

        uint128 fullAmount = fullTakerAmount(taker1PosId);

        vm.expectRevert(Errors.HealthNotImproved.selector);
        vm.prank(LIQUIDATOR);
        perp.liquidateTaker(taker1PosId, LIQUIDATION_FEE_RECIPIENT, 1);

        vm.prank(LIQUIDATOR);
        perp.liquidateTaker(taker1PosId, LIQUIDATION_FEE_RECIPIENT, fullAmount);

        Position memory taker1PosAfter = position(perp, taker1PosId);
        assertEq(taker1PosAfter.delta.amount0(), 0);
        assertEq(taker1PosAfter.delta.amount1(), 0);
        assertEq(taker1PosAfter.margin, 0);
        assertEq(perp.positionOwner(taker1PosId), address(0));
    }

    function test_liquidateTaker_Reverts_PartialHealthNotImprovedWhenFeeDominated() public {
        updateBeacon(INITIAL_INDEX * 11 / 20);
        perp.touch();

        skip(1 hours);
        perp.touch();

        skip(1 days);
        perp.touch();

        Position memory taker1PosBefore = position(perp, taker1PosId);
        OpenInterest memory oiBefore = perp.openInterest();
        uint256 liquidationFeeRecipientBalanceBefore = USDC.balanceOf(LIQUIDATION_FEE_RECIPIENT);

        vm.expectRevert(Errors.HealthNotImproved.selector);
        vm.prank(LIQUIDATOR);
        perp.liquidateTaker(taker1PosId, LIQUIDATION_FEE_RECIPIENT, 1);

        Position memory taker1PosAfter = position(perp, taker1PosId);
        OpenInterest memory oiAfter = perp.openInterest();
        assertEq(taker1PosAfter.delta.amount0(), taker1PosBefore.delta.amount0());
        assertEq(taker1PosAfter.margin, taker1PosBefore.margin);
        assertEq(oiAfter.long, oiBefore.long);
        assertEq(oiAfter.short, oiBefore.short);
        assertEq(USDC.balanceOf(LIQUIDATION_FEE_RECIPIENT), liquidationFeeRecipientBalanceBefore);
    }

    function test_liquidateTaker_LiquidationFeeUsesPreActionMarkPrice() public {
        IPricing spotIndexPricing = new SpotIndexPricing();
        vm.prank(address(marketGovernor));
        perp.setPricingModule(spotIndexPricing);

        updateBeacon(INITIAL_INDEX * 14 / 25);
        perp.touch();

        skip(1 hours);
        perp.touch();

        skip(1 days);
        perp.touch();

        uint128 perpAmount = fullTakerAmount(taker1PosId);
        (,, uint256 preAmmPrice,) = perp.poolState();
        (uint256 index,) = modules.beacon.index();
        uint256 preActionMark = spotIndexPricing.fairPrice(preAmmPrice, index, 0, 0);
        uint256 expectedLiqFee =
            uint256(perpAmount).fullMulDiv(preActionMark, Q96).fullMulDiv(modules.fees.liqFee(), E6);

        uint256 recipientBefore = USDC.balanceOf(LIQUIDATION_FEE_RECIPIENT);
        vm.recordLogs();
        vm.prank(LIQUIDATOR);
        perp.liquidateTaker(taker1PosId, LIQUIDATION_FEE_RECIPIENT, perpAmount);
        uint256 eventFee = _liqFeeFromLogs(address(perp), vm.getRecordedLogs(), IPerp.TakerLiquidated.selector);

        (,, uint256 postAmmPrice,) = perp.poolState();
        assertLt(postAmmPrice, preAmmPrice);
        uint256 paid = USDC.balanceOf(LIQUIDATION_FEE_RECIPIENT) - recipientBefore;
        assertEq(paid, expectedLiqFee, "sufficient leftover equity pays the pre-action-mark nominal");
        assertEq(eventFee, paid);
    }

    function test_liquidateTaker_Reverts_PositionDoesNotExist() public {
        vm.expectRevert(Errors.PositionDoesNotExist.selector);
        vm.prank(LIQUIDATOR);
        perp.liquidateTaker(taker2PosId + 1, LIQUIDATION_FEE_RECIPIENT, 1);
    }

    function test_liquidateTaker_Reverts_NonTakerPosition() public {
        vm.expectRevert(Errors.NonTakerPosition.selector);
        vm.prank(LIQUIDATOR);
        perp.liquidateTaker(makerPos1Id, LIQUIDATION_FEE_RECIPIENT, 1);
    }

    function test_liquidateTaker_Reverts_NotLiquidatable() public {
        uint128 perpAmount = fullTakerAmount(taker1PosId);
        vm.expectRevert(Errors.NotLiquidatable.selector);
        vm.prank(LIQUIDATOR);
        perp.liquidateTaker(taker1PosId, LIQUIDATION_FEE_RECIPIENT, perpAmount);
    }

    function test_liquidateTaker_IncludesLiquidationFeeInEligibility() public {
        Perp highLiqFeePerp = deployPerpWithLiqFee(1e6, "taker-high-liq-fee");

        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(highLiqFeePerp), MAKER_1_MARGIN);
        highLiqFeePerp.openMaker(maker1Params);
        vm.stopPrank();

        deal(USDC, MAKER_2_OPENER, MAKER_2_MARGIN);
        vm.startPrank(MAKER_2_OPENER);
        USDC.safeApprove(address(highLiqFeePerp), MAKER_2_MARGIN);
        highLiqFeePerp.openMaker(maker2Params);
        vm.stopPrank();

        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(highLiqFeePerp), TAKER_1_MARGIN);
        uint256 highLiqFeeTakerPosId = highLiqFeePerp.openTaker(taker1Params);
        vm.stopPrank();

        PositionPreview memory before = highLiqFeePerp.previewPosition(highLiqFeeTakerPosId);
        assertTrue(before.liquidatable);
        assertGt(before.equity, 0);
        assertLt(before.payableLiqFee, before.nominalLiqFee, "pre-action equity is below nominal");

        uint256 recipientBefore = USDC.balanceOf(LIQUIDATION_FEE_RECIPIENT);
        uint256 ownerBefore = USDC.balanceOf(TAKER_1_HOLDER);
        uint128 badDebtBefore = highLiqFeePerp.solvencyState().badDebt;
        uint80 insuranceBefore = highLiqFeePerp.feeFund().insurance;

        vm.recordLogs();
        vm.prank(LIQUIDATOR);
        highLiqFeePerp.liquidateTaker(
            highLiqFeeTakerPosId, LIQUIDATION_FEE_RECIPIENT, fullTakerAmount(highLiqFeePerp, highLiqFeeTakerPosId)
        );
        uint256 eventFee =
            _liqFeeFromLogs(address(highLiqFeePerp), vm.getRecordedLogs(), IPerp.TakerLiquidated.selector);

        uint256 paid = USDC.balanceOf(LIQUIDATION_FEE_RECIPIENT) - recipientBefore;
        assertEq(eventFee, paid);
        assertGt(paid, 0);
        assertLt(paid, before.payableLiqFee, "swap/execution losses are deducted before the cap");
        assertEq(USDC.balanceOf(TAKER_1_HOLDER), ownerBefore, "leftover equity went to the fee, not the owner");
        assertEq(highLiqFeePerp.solvencyState().badDebt, badDebtBefore, "reward did not mint bad debt");
        assertGe(highLiqFeePerp.feeFund().insurance, insuranceBefore, "reward did not consume insurance");
        assertEq(highLiqFeePerp.positionOwner(highLiqFeeTakerPosId), address(0));
    }

    function test_liquidateTaker_SelfLiquidationCannotExtractMoreThanEquity() public {
        Perp highLiqFeePerp = deployPerpWithLiqFee(1e6, "taker-self-liq");
        _seedBook(highLiqFeePerp);
        uint256 posId = _openTaker(highLiqFeePerp, TAKER_1_OPENER, taker1Params);

        PositionPreview memory before = highLiqFeePerp.previewPosition(posId);
        uint256 holderBefore = USDC.balanceOf(TAKER_1_HOLDER);

        vm.prank(TAKER_1_HOLDER);
        highLiqFeePerp.liquidateTaker(posId, TAKER_1_HOLDER, fullTakerAmount(highLiqFeePerp, posId));

        uint256 extracted = USDC.balanceOf(TAKER_1_HOLDER) - holderBefore;
        assertLt(extracted, before.nominalLiqFee, "cannot extract the uncapped notional fee");
        assertLe(extracted, before.payableLiqFee);
        assertEq(highLiqFeePerp.positionOwner(posId), address(0));
    }

    function test_liquidateTaker_ExistingBadDebtHaircutsFundedReward() public {
        Perp highLiqFeePerp = deployPerpWithLiqFee(1e6, "taker-baddebt-haircut");
        _seedBook(highLiqFeePerp);

        uint256 thinId = _openTaker(highLiqFeePerp, TAKER_1_OPENER, taker1Params);

        updateBeacon(INITIAL_INDEX * 1 / 2);
        highLiqFeePerp.touch();
        skip(1 hours);
        highLiqFeePerp.touch();
        skip(1 days);
        highLiqFeePerp.touch();

        vm.prank(LIQUIDATOR);
        highLiqFeePerp.liquidateTaker(thinId, LIQUIDATION_FEE_RECIPIENT, fullTakerAmount(highLiqFeePerp, thinId));
        uint128 badDebt = highLiqFeePerp.solvencyState().badDebt;
        assertGt(badDebt, 0, "seed bad debt");

        updateBeacon(INITIAL_INDEX);
        highLiqFeePerp.touch();

        WidePriceImpact wide = new WidePriceImpact();
        vm.prank(address(marketGovernor));
        highLiqFeePerp.setPriceImpactModule(wide);

        OpenTakerParams memory solvent = taker1Params;
        solvent.holder = TAKER_2_HOLDER;
        uint256 solventId = _openTaker(highLiqFeePerp, TAKER_2_OPENER, solvent);
        PositionPreview memory before = highLiqFeePerp.previewPosition(solventId);
        assertTrue(before.liquidatable);
        assertGt(before.payableLiqFee, 0);

        uint256 recipientBefore = USDC.balanceOf(LIQUIDATION_FEE_RECIPIENT);
        vm.recordLogs();
        vm.prank(LIQUIDATOR);
        highLiqFeePerp.liquidateTaker(solventId, LIQUIDATION_FEE_RECIPIENT, fullTakerAmount(highLiqFeePerp, solventId));
        uint256 eventFee =
            _liqFeeFromLogs(address(highLiqFeePerp), vm.getRecordedLogs(), IPerp.TakerLiquidated.selector);

        uint256 received = USDC.balanceOf(LIQUIDATION_FEE_RECIPIENT) - recipientBefore;
        assertGt(eventFee, 0, "solvent close pays a funded reward");
        assertLt(received, eventFee, "existing bad debt haircuts the funded reward");
        assertLt(highLiqFeePerp.solvencyState().badDebt, badDebt, "haircut extinguishes bad debt");
    }

    function test_liquidateTaker_Reverts_ZeroAmount() public {
        vm.expectRevert(Errors.ZeroDelta.selector);
        vm.prank(LIQUIDATOR);
        perp.liquidateTaker(taker1PosId, LIQUIDATION_FEE_RECIPIENT, 0);
    }

    function test_liquidateTaker_Reverts_AmountTooLarge() public {
        uint128 perpAmount = fullTakerAmount(taker1PosId) + 1;
        vm.expectRevert(Errors.MaxAmtExceeded.selector);
        vm.prank(LIQUIDATOR);
        perp.liquidateTaker(taker1PosId, LIQUIDATION_FEE_RECIPIENT, perpAmount);
    }

    function test_liquidateTaker_Reverts_NegativeResidualMargin() public {
        updateBeacon(INITIAL_INDEX * 1 / 2);
        perp.touch();

        skip(1 hours);
        perp.touch();

        skip(1 days);
        perp.touch();

        uint128 perpAmount = fullTakerAmount(taker1PosId) / 10;

        vm.expectRevert(Errors.NegativeMargin.selector);
        vm.prank(LIQUIDATOR);
        perp.liquidateTaker(taker1PosId, LIQUIDATION_FEE_RECIPIENT, perpAmount);
    }

    /// @dev Characterizes the eligibility/close-fee band: liquidation eligibility subtracts only
    /// the explicit liquidation fee, while the forced close also charges swap fees from the same
    /// margin. On a market misparameterized with a taker liq ratio (0.5%) below its total swap-fee
    /// rate (~2.1%), the first gate-passing (boundary) liquidation — pre-close equity still just
    /// above the gate — realizes negative equity and books bad debt. With default-scale ratios
    /// (5% liq vs ~1.1% fees) the same band is absorbed harmlessly; setting the ratio above the
    /// closing costs is the module owner's responsibility (see IMarginRatios GUIDELINES).
    function test_liquidateTaker_ThinLiqRatioBooksBadDebtFromCloseFees() public {
        Modules memory thinModules = modules;
        thinModules.fees = new FlatFees(0.0001e6, 0.001e6, 0.02e6, 0.01e18, 0.01e18, 0.001e6);
        thinModules.marginRatios = new FlatMarginRatios(1e6, 0.9e6, 0.8e6, 0.1e6, 0.005e6, 0.002e6);
        // mark at the AMM price so the eligibility gate and the realized close price agree; equity
        // is drained by funding, isolating the close-fee band from mark/AMM divergence
        thinModules.pricing = new AmmPricing();
        Perp thinPerp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER,
                address(marketGovernor),
                thinModules,
                EMA_WINDOW,
                LATENCY,
                bytes32("thin-liq-ratio"),
                openWithdrawalConfig()
            )
        );

        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(thinPerp), MAKER_1_MARGIN);
        thinPerp.openMaker(maker1Params);
        vm.stopPrank();

        deal(USDC, MAKER_2_OPENER, MAKER_2_MARGIN);
        vm.startPrank(MAKER_2_OPENER);
        USDC.safeApprove(address(thinPerp), MAKER_2_MARGIN);
        thinPerp.openMaker(maker2Params);
        vm.stopPrank();

        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(thinPerp), TAKER_1_MARGIN);
        uint256 posId = thinPerp.openTaker(taker1Params);
        vm.stopPrank();

        uint256 ownerBalanceBefore = USDC.balanceOf(TAKER_1_HOLDER);
        uint128 perpAmount = fullTakerAmount(thinPerp, posId);

        // cache a funding rate that drains the long taker's margin over time
        updateBeacon(INITIAL_INDEX / 2);
        thinPerp.touch();
        skip(1 hours);
        thinPerp.touch();

        // walk time forward in small steps (failed attempts revert, leaving state untouched) and
        // liquidate at the FIRST eligible step: pre-close equity is then just under the gate
        bool liquidated;
        uint256 revertedSteps;
        for (uint256 i = 1; i <= 200; i++) {
            skip(10 minutes);
            vm.prank(LIQUIDATOR);
            try thinPerp.liquidateTaker(posId, LIQUIDATION_FEE_RECIPIENT, perpAmount) {
                liquidated = true;
                break;
            } catch {
                revertedSteps++;
            }
        }

        assertTrue(liquidated, "boundary liquidation executed");
        assertGt(revertedSteps, 0, "gate held above the boundary (not deep insolvency)");
        // the gate passed with positive fee-exclusive equity, yet mandatory close swap fees pushed
        // realized equity negative: bad debt is booked and the owner receives nothing
        assertGt(thinPerp.solvencyState().badDebt, 0, "close fees realized bad debt at the boundary");
        assertEq(USDC.balanceOf(TAKER_1_HOLDER), ownerBalanceBefore, "no equity payout to the owner");
    }

    function fullTakerAmount(uint256 posId) internal view returns (uint128) {
        return int256(position(perp, posId).delta.amount0()).abs().toUint128();
    }

    function fullTakerAmount(Perp targetPerp, uint256 posId) internal view returns (uint128) {
        return int256(position(targetPerp, posId).delta.amount0()).abs().toUint128();
    }

    function deployPerpWithLiqFee(uint24 liqFee, string memory salt) internal returns (Perp targetPerp) {
        Modules memory targetModules = modules;
        targetModules.fees = new FlatFees(0.0001e6, 0.001e6, 0.01e6, 0.01e18, 0.01e18, liqFee);
        targetPerp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER,
                address(marketGovernor),
                targetModules,
                EMA_WINDOW,
                LATENCY,
                keccak256(bytes(salt)),
                openWithdrawalConfig()
            )
        );
    }

    function _seedBook(Perp targetPerp) internal {
        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(targetPerp), MAKER_1_MARGIN);
        targetPerp.openMaker(maker1Params);
        vm.stopPrank();

        deal(USDC, MAKER_2_OPENER, MAKER_2_MARGIN);
        vm.startPrank(MAKER_2_OPENER);
        USDC.safeApprove(address(targetPerp), MAKER_2_MARGIN);
        targetPerp.openMaker(maker2Params);
        vm.stopPrank();
    }

    function _openTaker(Perp targetPerp, address opener, OpenTakerParams memory params)
        internal
        returns (uint256 posId)
    {
        deal(USDC, opener, params.margin);
        vm.startPrank(opener);
        USDC.safeApprove(address(targetPerp), params.margin);
        posId = targetPerp.openTaker(params);
        vm.stopPrank();
    }

    function _liqFeeFromLogs(address market, Vm.Log[] memory logs, bytes32 sig) internal pure returns (uint256 fee) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == market && logs[i].topics[0] == sig) {
                (, fee) = abi.decode(logs[i].data, (uint128, uint256));
                return fee;
            }
        }
        revert("missing liquidation event");
    }
}
