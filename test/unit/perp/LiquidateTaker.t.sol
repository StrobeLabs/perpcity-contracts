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
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {FlatFees, FlatMarginRatios, SettableMarginRatios, WidePriceImpact} from "../../utils/PerpTestModules.sol";
import {IMarginRatios} from "../../../src/interfaces/modules/IMarginRatios.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {Fees as ProductionFees} from "../../../src/modules/Fees.sol";
import {Funding as ProductionFunding} from "../../../src/modules/Funding.sol";
import {Pricing as ProductionPricing} from "../../../src/modules/Pricing.sol";
import {PriceImpact as ProductionPriceImpact} from "../../../src/modules/PriceImpact.sol";
import {PerpLiquidationLogic} from "src/libraries/PerpLiquidationLogic.sol";
import {PerpLogic} from "src/libraries/PerpLogic.sol";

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

contract Issue363HealthHarness {
    function healthImproved(int256 equityBefore, uint256 valBefore, int256 equityAfter, uint256 valAfter)
        external
        pure
        returns (bool)
    {
        return PerpLogic.healthImproved(equityBefore, valBefore, equityAfter, valAfter);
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

        skip(4 hours); // liquidatable. The 10% band exceeds the 5% liquidation ratio, so the close reserve pays 0.
        perp.touch();

        Position memory taker1PosBefore = position(perp, taker1PosId);
        uint128 perpAmount = fullTakerAmount(taker1PosId) / 10;
        uint256 recipientBefore = USDC.balanceOf(LIQUIDATION_FEE_RECIPIENT);

        vm.recordLogs();
        vm.prank(LIQUIDATOR);
        perp.liquidateTaker(taker1PosId, LIQUIDATION_FEE_RECIPIENT, perpAmount);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 eventFee = _liqFeeFromLogs(address(perp), logs, IPerp.TakerLiquidated.selector);
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == IPerp.TakerAdjusted.selector) {
                (,,,,, int256 foldedQuote) =
                    abi.decode(logs[i].data, (uint256, int128, SwapResult, int256, uint256, int256));
                assertEq(foldedQuote, 0, "liquidateTaker foldedQuote");
                break;
            }
        }

        Position memory taker1PosAfter = position(perp, taker1PosId);
        assertEq(taker1PosAfter.delta.amount0(), taker1PosBefore.delta.amount0() - int128(perpAmount));
        assertEq(perp.positionOwner(taker1PosId), TAKER_1_HOLDER);
        uint256 paid = USDC.balanceOf(LIQUIDATION_FEE_RECIPIENT) - recipientBefore;
        assertEq(eventFee, paid);
        assertEq(paid, 0);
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

    uint8 internal constant LIQ_OK = 0;
    uint8 internal constant LIQ_NOT_LIQUIDATABLE = 1;
    uint8 internal constant LIQ_HEALTH_NOT_IMPROVED = 2;
    uint8 internal constant LIQ_PRICE_IMPACT = 3;
    uint256 internal thinBookNonce;

    function test_liquidateTaker_RevertWhen_PartialOnNegativeEquity() public {
        Modules memory m = modules;
        m.marginRatios = new SettableMarginRatios();
        m.priceImpact = new WidePriceImpact();
        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER,
                address(marketGovernor),
                m,
                EMA_WINDOW,
                LATENCY,
                "negativeEquityPartial",
                openWithdrawalConfig()
            )
        );
        openThinBookMaker(10_000e6, 36870, 40950, 1_500e6);
        uint256 victim = openThinBookTaker(6e6, 0.9e6);
        openThinBookTaker(2_000e6, -15e6);
        updateBeacon(INITIAL_INDEX * 87 / 100);
        vm.warp(block.timestamp + 2 hours);
        perp.touch();

        PositionPreview memory preview = perp.previewPosition(victim);
        assertLt(preview.equity, 0);
        assertTrue(preview.liquidatable);

        vm.expectRevert(Errors.HealthNotImproved.selector);
        perp.liquidateTaker(victim, LIQUIDATION_FEE_RECIPIENT, 0.45e6);

        perp.liquidateTaker(victim, LIQUIDATION_FEE_RECIPIENT, 0.9e6);
        assertEq(perp.positionOwner(victim), address(0));
    }

    function test_liquidateTaker_NoActionBetweenBackstopRatioAndClosingCost() public {
        (uint256 victim, uint256 size) = openThinBookVictim(25_000, "noActionBand", modules.marginRatios);
        PositionPreview memory preview = perp.previewPosition(victim);
        assertGt(preview.equity, 0);
        assertTrue(preview.liquidatable);
        assertFalse(preview.backstoppable);

        uint256[7] memory pcts = [uint256(100), 90, 50, 25, 10, 5, 1];
        uint8[7] memory expected = [
            LIQ_PRICE_IMPACT,
            LIQ_PRICE_IMPACT,
            LIQ_PRICE_IMPACT,
            LIQ_HEALTH_NOT_IMPROVED,
            LIQ_HEALTH_NOT_IMPROVED,
            LIQ_HEALTH_NOT_IMPROVED,
            LIQ_HEALTH_NOT_IMPROVED
        ];
        for (uint256 i; i < 7; ++i) {
            assertEq(liquidationOutcome(victim, size * pcts[i] / 100), expected[i], vm.toString(pcts[i]));
        }
        assertEq(backstopOutcome(victim), LIQ_NOT_LIQUIDATABLE, "backstop");
    }

    function test_liquidateTaker_PartialAvailabilityByHealthAndSize() public {
        uint256[6] memory healths = [uint256(55_000), 45_000, 35_000, 32_000, 30_000, 25_000];
        uint8[5][6] memory expected = [
            [uint8(1), 1, 1, 1, 3],
            [uint8(0), 0, 0, 2, 3],
            [uint8(0), 2, 2, 2, 3],
            [uint8(2), 2, 2, 2, 3],
            [uint8(2), 2, 2, 2, 3],
            [uint8(2), 2, 2, 2, 3]
        ];
        for (uint256 h; h < 6; ++h) {
            uint256 snapshot = vm.snapshotState();
            (uint256 victim, uint256 size) = openThinBookVictim(healths[h], bytes32(h + 100), modules.marginRatios);
            assertLiquidationRow(victim, size, expected[h], healths[h]);
            vm.revertToState(snapshot);
        }
    }

    function test_liquidateTaker_BackstopAboveClosingCostLeavesNoGap() public {
        SettableMarginRatios ratios = new SettableMarginRatios();
        ratios.setTakerMarginRatios(0.1e6, 0.06e6, 0.04e6);
        uint256[7] memory healths = [uint256(65_000), 55_000, 45_000, 35_000, 32_000, 30_000, 25_000];
        uint8[5][7] memory expected = [
            [uint8(1), 1, 1, 1, 3],
            [uint8(0), 0, 0, 2, 3],
            [uint8(0), 0, 0, 2, 3],
            [uint8(0), 2, 2, 2, 3],
            [uint8(2), 2, 2, 2, 3],
            [uint8(2), 2, 2, 2, 3],
            [uint8(2), 2, 2, 2, 3]
        ];
        uint8[7] memory expectedBackstop = [uint8(1), 1, 1, 0, 0, 0, 0];
        for (uint256 h; h < 7; ++h) {
            uint256 snapshot = vm.snapshotState();
            (uint256 victim, uint256 size) = openThinBookVictim(healths[h], bytes32(h + 200), ratios);
            assertLiquidationRow(victim, size, expected[h], healths[h]);
            assertEq(backstopOutcome(victim), expectedBackstop[h], string.concat("backstop ", vm.toString(healths[h])));
            vm.revertToState(snapshot);
        }
    }

    function assertLiquidationRow(uint256 victim, uint256 size, uint8[5] memory expected, uint256 health) internal {
        uint256[5] memory pcts = [uint256(1), 5, 10, 25, 50];
        for (uint256 i; i < 5; ++i) {
            assertEq(
                liquidationOutcome(victim, size * pcts[i] / 100),
                expected[i],
                string.concat("health ", vm.toString(health), " pct ", vm.toString(pcts[i]))
            );
        }
    }

    function liquidationOutcome(uint256 victim, uint256 amount) internal returns (uint8 outcome) {
        uint256 snapshot = vm.snapshotState();
        try perp.liquidateTaker(victim, LIQUIDATION_FEE_RECIPIENT, uint128(amount)) {}
        catch (bytes memory err) {
            outcome = outcomeCode(err);
        }
        vm.revertToState(snapshot);
    }

    function backstopOutcome(uint256 victim) internal returns (uint8 outcome) {
        uint256 snapshot = vm.snapshotState();
        deal(USDC, address(this), 100e6);
        USDC.safeApprove(address(perp), 100e6);
        try perp.backstopTaker(victim, 100e6, address(this), EXPIRE_AFTER) {}
        catch (bytes memory err) {
            outcome = outcomeCode(err);
        }
        vm.revertToState(snapshot);
    }

    function outcomeCode(bytes memory err) internal pure returns (uint8) {
        bytes4 selector = bytes4(err);
        if (selector == Errors.NotLiquidatable.selector) return LIQ_NOT_LIQUIDATABLE;
        if (selector == Errors.HealthNotImproved.selector) return LIQ_HEALTH_NOT_IMPROVED;
        if (selector == Errors.PriceImpactTooHigh.selector) return LIQ_PRICE_IMPACT;
        return type(uint8).max;
    }

    function openThinBookVictim(uint256 healthE6, bytes32 salt, IMarginRatios ratios)
        internal
        returns (uint256 victim, uint256 size)
    {
        Modules memory m = modules;
        m.marginRatios = ratios;
        m.fees = new FlatFees(100, 1000, 20000, 0, 0, 10000);
        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), m, EMA_WINDOW, LATENCY, salt, openWithdrawalConfig()
            )
        );
        openThinBookMaker(1_000e6, 33000, 45000, 5e7);
        (uint256 deep, address deepHolder) = openThinBookMaker(3_000e6, 38700, 39540, 5e9);
        victim = openThinBookTaker(6.5e6, 1e6);

        vm.prank(deepHolder);
        perp.adjustMaker(
            AdjustMakerParams({
                posId: deep,
                marginDelta: 0,
                liquidityDelta: -int128(5e9),
                amt0Limit: 0,
                amt1Limit: 0,
                deadline: EXPIRE_AFTER
            })
        );

        Position memory pos = perp.positions(victim);
        size = uint256(int256(pos.delta.amount0()));
        int256 cash = int256(uint256(pos.margin)) + pos.delta.amount1();
        uint256 targetMark = uint256(-cash).fullMulDiv(Q96 * E6, size * (E6 - healthE6));
        (, uint160 sqrtPrice,, uint128 liquidity) = perp.poolState();
        uint160 sqrtTarget = uint160(targetMark.mulSqrt(Q96));
        openThinBookTaker(100e6, -int256(SqrtPriceMath.getAmount0Delta(sqrtTarget, sqrtPrice, liquidity, true)));
        (,, uint256 ammPrice,) = perp.poolState();
        updateBeacon(ammPrice);
    }

    function openThinBookMaker(uint128 margin, int24 tickLower, int24 tickUpper, uint128 liquidity)
        internal
        returns (uint256 posId, address holder)
    {
        holder = address(uint160(0xA0A0000 + ++thinBookNonce));
        deal(USDC, holder, margin);
        vm.startPrank(holder);
        USDC.safeApprove(address(perp), margin);
        posId = perp.openMaker(
            OpenMakerParams({
                holder: holder,
                margin: margin,
                tickLower: tickLower,
                tickUpper: tickUpper,
                liquidity: liquidity,
                maxAmt0In: MAX_AMT0_IN,
                maxAmt1In: MAX_AMT1_IN,
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();
    }

    function openThinBookTaker(uint128 margin, int256 perpDelta) internal returns (uint256 posId) {
        address holder = address(uint160(0xB0B0000 + ++thinBookNonce));
        deal(USDC, holder, margin);
        vm.startPrank(holder);
        USDC.safeApprove(address(perp), margin);
        posId = perp.openTaker(
            OpenTakerParams({
                holder: holder,
                margin: margin,
                perpDelta: perpDelta,
                amt1Limit: perpDelta > 0 ? type(uint256).max : 0,
                maxTotalFee: type(uint256).max,
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();
    }

    address internal markDragger = makeAddr("markDragger");

    function test_liquidateTaker_MarkDragLiquidatesMaxLeverageShortWithoutArbitrage_WideBand() public {
        (uint256 minutesToLiquidatable, int256 draggerPnl) = dragMarkUntilLiquidatable(0.1e18, 0.09e18, "markDragWide");
        assertLe(minutesToLiquidatable, 5);
        assertGt(draggerPnl, 0, "dragging the mark pays without arbitrage");
    }

    function test_liquidateTaker_MarkDragLiquidatesMaxLeverageShortWithoutArbitrage_NarrowBand() public {
        (uint256 minutesToLiquidatable, int256 draggerPnl) =
            dragMarkUntilLiquidatable(0.02e18, 0.012e18, "markDragNarrow");
        assertGt(minutesToLiquidatable, 5, "a narrow band slows the drag");
        assertLe(minutesToLiquidatable, 30);
        assertGt(draggerPnl, 0, "dragging the mark pays without arbitrage");
    }

    function dragMarkUntilLiquidatable(uint256 priceImpactBound, uint256 pushAboveMark, bytes32 salt)
        internal
        returns (uint256 minutesToLiquidatable, int256 draggerPnl)
    {
        SettableMarginRatios ratios = new SettableMarginRatios();
        ratios.setTakerMarginRatios(0.1e6, 0.07e6, 0.04e6);
        Modules memory m = modules;
        m.marginRatios = ratios;
        m.pricing = new ProductionPricing(address(this), 0.1e18);
        m.priceImpact = new ProductionPriceImpact(address(this), priceImpactBound);
        m.funding = new ProductionFunding(address(this), 0.05e18, 1e18);
        m.fees = new ProductionFees(
            address(this),
            100,
            1000,
            ProductionFees.LpFeeConfig({
                startFee: 5000,
                targetFee: 100,
                liquidityDecay: 15000000,
                volatilityScaler: 200000,
                maxFeeMultiplier: 1500000
            }),
            0.8e18,
            0.0125e18,
            0.45e18,
            5000
        );
        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), m, EMA_WINDOW, LATENCY, salt, openWithdrawalConfig()
            )
        );
        openThinBookMaker(1_000_000e6, 33000, 45000, 30e9);
        uint256 victim = openThinBookTaker(55e6, -10e6);

        deal(USDC, markDragger, 1_000_000e6);
        uint256 startBalance = USDC.balanceOf(markDragger);
        uint256[] memory pushes = new uint256[](60);
        uint256 pushCount;
        uint256 timestamp = block.timestamp;
        for (uint256 i; i < 60; ++i) {
            if (perp.previewPosition(victim).liquidatable) {
                minutesToLiquidatable = i;
                break;
            }
            uint256 mark = perp.previewPosition(victim).markPrice;
            (, uint160 sqrtPrice,, uint128 liquidity) = perp.poolState();
            uint160 target = uint160(mark.mulWad(1e18 + pushAboveMark).mulSqrt(Q96));
            if (target > sqrtPrice) {
                uint256 perps = SqrtPriceMath.getAmount0Delta(sqrtPrice, target, liquidity, false);
                if (perps > 2) {
                    pushes[pushCount++] = openDraggerTaker(int256(perps), perps.fullMulDiv(mark, Q96) / 5 + 10e6);
                }
            }
            timestamp += 1 minutes;
            vm.warp(timestamp);
            perp.touch();
        }
        assertGt(minutesToLiquidatable, 0, "victim became liquidatable");

        vm.prank(markDragger);
        perp.liquidateTaker(victim, markDragger, 10e6);
        assertEq(perp.positionOwner(victim), address(0), "victim fully liquidated");

        bool unwound;
        for (uint256 step; step < 60 && !unwound; ++step) {
            unwound = true;
            for (uint256 i; i < pushCount; ++i) {
                if (perp.positionOwner(pushes[i]) == address(0)) continue;
                int256 size = int256(perp.positions(pushes[i]).delta.amount0());
                vm.startPrank(markDragger);
                try perp.adjustTaker(
                    AdjustTakerParams(pushes[i], 0, -size, 0, type(uint256).max, true, EXPIRE_AFTER)
                ) {}
                catch {
                    try perp.adjustTaker(
                        AdjustTakerParams(pushes[i], 0, -size / 4, 0, type(uint256).max, true, EXPIRE_AFTER)
                    ) {}
                        catch {}
                }
                vm.stopPrank();
                if (perp.positionOwner(pushes[i]) != address(0)) unwound = false;
            }
            timestamp += 1 minutes;
            vm.warp(timestamp);
            perp.touch();
        }
        assertTrue(unwound, "dragger fully unwinds");
        draggerPnl = int256(USDC.balanceOf(markDragger)) - int256(startBalance);
    }

    function openDraggerTaker(int256 perpDelta, uint256 margin) internal returns (uint256 posId) {
        vm.startPrank(markDragger);
        USDC.safeApprove(address(perp), margin);
        posId = perp.openTaker(
            OpenTakerParams(markDragger, uint128(margin), perpDelta, type(uint256).max, type(uint256).max, EXPIRE_AFTER)
        );
        vm.stopPrank();
    }

    address internal issue363Slicer = makeAddr("issue363Slicer");
    uint256 internal issue363Partials;

    /// @dev Issue #363 regression: an execution-insolvent long pays no reward in one shot or in slices, and
    /// the slices do not book extra insurance loss or bad debt. The cap is the worst-case remainder close.
    function test_issue363_liquidateTaker_SplitLiquidationRewardsBecomeSystemDebt() public {
        uint256 victimId = _issue363OpenExecutionInsolventVictim();
        PositionPreview memory pv = perp.previewPosition(victimId);
        assertTrue(pv.liquidatable, "victim is liquidatable");
        assertGt(pv.equity, 0, "victim is solvent at the mark");
        uint256 size = uint256(uint128(perp.positions(victimId).delta.amount0()));
        uint256 snapshot = vm.snapshotState();

        (uint256 oneShotReward, int256 oneShotLoss) = _issue363SliceLiquidation(victimId, size, size);

        vm.revertToState(snapshot);
        (uint256 splitReward, int256 splitLoss) = _issue363SliceLiquidation(victimId, size, size / 20);
        assertEq(issue363Partials, 4, "four 5% slices succeed before the freeze");

        vm.revertToState(snapshot);
        int256 largeNetBefore =
            int256(uint256(perp.feeFund().insurance)) - int256(uint256(perp.solvencyState().badDebt));
        uint256 largeBalanceBefore = USDC.balanceOf(issue363Slicer);
        // A 90% slice of this book reverts HealthNotImproved, so it cannot pay a reward. 20% is one
        // partial as large as the four 5% slices that still improve health.
        uint256 largeFirst = size / 5;
        vm.prank(issue363Slicer);
        perp.liquidateTaker(victimId, issue363Slicer, uint128(largeFirst));
        uint128 largeRest = uint128(perp.positions(victimId).delta.amount0());
        vm.prank(issue363Slicer);
        perp.liquidateTaker(victimId, issue363Slicer, largeRest);
        assertEq(perp.positionOwner(victimId), address(0), "large path fully liquidated");
        uint256 largeReward = USDC.balanceOf(issue363Slicer) - largeBalanceBefore;
        int256 largeLoss = largeNetBefore
            - (int256(uint256(perp.feeFund().insurance)) - int256(uint256(perp.solvencyState().badDebt)));

        assertEq(oneShotReward, 0, "one-shot close of an execution-insolvent position pays no reward");
        assertEq(splitReward, 0, "close-cost reserve forbids intermediate slice rewards");
        assertEq(largeReward, 0, "a 20% partial of an execution-insolvent position pays no reward");
        assertApproxEqAbs(splitLoss, oneShotLoss, 100, "split path must not mint extra system loss vs one-shot");
        assertApproxEqAbs(largeLoss, oneShotLoss, 100, "20% partial must not mint extra system loss vs one-shot");
    }

    /// @dev Health above the long close reserve and below the 7% liquidation ratio still pays the nominal slice fee.
    function test_issue363_PartialAboveCloseReservePaysNominal() public {
        uint256 victimId = _issue363OpenLongAtHealth(0.04e6, "issue363AboveReserve");
        uint256 health = _healthE6(victimId);
        assertGt(health, 0.038e6, "above the long close reserve");
        assertLt(health, 0.07e6, "still liquidatable");

        uint256 size = uint256(uint128(perp.positions(victimId).delta.amount0()));
        uint128 slice = uint128(size / 10);
        PositionPreview memory before = perp.previewPosition(victimId);
        uint256 nominal = uint256(slice).fullMulDiv(before.markPrice, Q96).fullMulDiv(perp.modules().fees.liqFee(), E6);
        uint256 recipientBefore = USDC.balanceOf(issue363Slicer);

        vm.prank(issue363Slicer);
        perp.liquidateTaker(victimId, issue363Slicer, slice);

        uint256 paid = USDC.balanceOf(issue363Slicer) - recipientBefore;
        assertEq(paid, nominal, "cap does not bind above the close reserve");

        PositionPreview memory post = perp.previewPosition(victimId);
        uint256 reserve = _issue363CloseReserve(
            post.markPrice, uint256(uint128(perp.positions(victimId).delta.amount0())), post.value, true
        );
        assertGe(post.equity, reserve.toInt256(), "remainder still covers its close");
    }

    /// @dev Health below the close reserve pays the partial nothing. The later full close of that deep book still pays.
    function test_issue363_PartialBelowCloseReservePaysNothing() public {
        uint256 victimId = _issue363OpenLongAtHealth(0.03e6, "issue363BelowReserve");
        uint256 health = _healthE6(victimId);
        assertGt(health, 0.02e6, "above a deep fill's fee");
        assertLt(health, 0.038e6, "below the long close reserve");

        uint256 size = uint256(uint128(perp.positions(victimId).delta.amount0()));
        uint128 slice = uint128(size / 10);
        uint256 recipientBefore = USDC.balanceOf(issue363Slicer);
        vm.prank(issue363Slicer);
        perp.liquidateTaker(victimId, issue363Slicer, slice);
        assertEq(USDC.balanceOf(issue363Slicer) - recipientBefore, 0, "partial reserves the adverse edge");

        uint128 rest = uint128(perp.positions(victimId).delta.amount0());
        recipientBefore = USDC.balanceOf(issue363Slicer);
        vm.prank(issue363Slicer);
        perp.liquidateTaker(victimId, issue363Slicer, rest);
        assertGt(USDC.balanceOf(issue363Slicer) - recipientBefore, 0, "full close of the deep book still pays");
        assertEq(perp.positionOwner(victimId), address(0));
    }

    /// @dev Short twin of the above-reserve partial: health above this side's close reserve still pays the nominal fee.
    function test_issue363_ShortPartialAboveCloseReservePaysNominal() public {
        uint256 victimId = _issue363OpenAtHealth(0.04e6, "issue363AboveReserveShort", false);
        uint256 health = _healthE6(victimId);
        PositionPreview memory before = perp.previewPosition(victimId);
        assertTrue(before.liquidatable, "short is liquidatable");
        assertLt(perp.positions(victimId).delta.amount0(), 0, "short");
        uint256 size = uint256(uint128(-perp.positions(victimId).delta.amount0()));
        uint256 reserveE6 =
            _issue363CloseReserve(before.markPrice, size, before.value, false).fullMulDiv(E6, before.value);
        assertGt(health, reserveE6, "above the short close reserve");
        assertLt(health, 0.07e6, "still liquidatable");

        uint128 slice = uint128(size / 10);
        uint256 nominal = uint256(slice).fullMulDiv(before.markPrice, Q96).fullMulDiv(perp.modules().fees.liqFee(), E6);
        uint256 recipientBefore = USDC.balanceOf(issue363Slicer);

        vm.prank(issue363Slicer);
        perp.liquidateTaker(victimId, issue363Slicer, slice);

        uint256 paid = USDC.balanceOf(issue363Slicer) - recipientBefore;
        assertEq(paid, nominal, "cap does not bind above the close reserve");

        PositionPreview memory post = perp.previewPosition(victimId);
        uint256 reserve = _issue363CloseReserve(
            post.markPrice, uint256(uint128(-perp.positions(victimId).delta.amount0())), post.value, false
        );
        assertGe(post.equity, reserve.toInt256(), "remainder still covers its close");
    }

    /// @dev Short twin of the below-reserve partial: the slice pays nothing, and the later full close still pays.
    function test_issue363_ShortPartialBelowCloseReservePaysNothing() public {
        uint256 victimId = _issue363OpenAtHealth(0.03e6, "issue363BelowReserveShort", false);
        uint256 health = _healthE6(victimId);
        PositionPreview memory before = perp.previewPosition(victimId);
        assertTrue(before.liquidatable, "short is liquidatable");
        assertLt(perp.positions(victimId).delta.amount0(), 0, "short");
        uint256 size = uint256(uint128(-perp.positions(victimId).delta.amount0()));
        uint256 reserveE6 =
            _issue363CloseReserve(before.markPrice, size, before.value, false).fullMulDiv(E6, before.value);
        assertGt(health, 0.02e6, "above a deep fill's fee");
        assertLt(health, reserveE6, "below the short close reserve");

        uint128 slice = uint128(size / 10);
        uint256 recipientBefore = USDC.balanceOf(issue363Slicer);
        vm.prank(issue363Slicer);
        perp.liquidateTaker(victimId, issue363Slicer, slice);
        assertEq(USDC.balanceOf(issue363Slicer) - recipientBefore, 0, "partial reserves the adverse edge");

        uint128 rest = uint128(-perp.positions(victimId).delta.amount0());
        recipientBefore = USDC.balanceOf(issue363Slicer);
        vm.prank(issue363Slicer);
        perp.liquidateTaker(victimId, issue363Slicer, rest);
        assertGt(USDC.balanceOf(issue363Slicer) - recipientBefore, 0, "full close of the deep book still pays");
        assertEq(perp.positionOwner(victimId), address(0));
    }

    /// @dev A reserve that zeros the payout still scores the equity-capped nominal fee, so this slice stays frozen.
    function test_issue363_NominalFeeKeepsDeadZone() public {
        uint256 victimId = _issue363OpenLongAtHealth(0.002e6, "issue363DeadZone");
        uint256 health = _healthE6(victimId);
        assertGt(health, 0);
        assertLt(health, 0.005e6, "below the 0.5% liquidation fee");

        uint256 size = uint256(uint128(perp.positions(victimId).delta.amount0()));
        vm.expectRevert(Errors.HealthNotImproved.selector);
        vm.prank(issue363Slicer);
        perp.liquidateTaker(victimId, issue363Slicer, uint128(size / 100));
    }

    /// @dev Closing the position so the swap ends on the adverse edge costs no more than the reserve.
    function test_issue363_AdverseEdgeCloseCostsAtMostTheReserve() public {
        uint256 victimId = _issue363OpenLongAtHealth(0.04e6, "issue363AdverseEdge");
        uint256 size = uint256(uint128(perp.positions(victimId).delta.amount0()));
        PositionPreview memory preview = perp.previewPosition(victimId);
        (uint256 sqrtMin,) = perp.modules().priceImpact.sqrtPriceBounds(0, 0, 0, 0, preview.markPrice);
        (, uint160 sqrtPrice,, uint128 liquidity) = perp.poolState();
        uint160 sqrtStart = _sqrtStartForSell(uint160(sqrtMin), sqrtPrice, liquidity, size);
        _issue363MovePoolToward(sqrtStart);

        preview = perp.previewPosition(victimId);
        uint256 reserve = _issue363CloseReserve(preview.markPrice, size, preview.value, true);
        address owner = perp.positionOwner(victimId);
        uint256 ownerBefore = USDC.balanceOf(owner);
        uint256 liqBefore = USDC.balanceOf(issue363Slicer);
        int256 equityBefore = preview.equity;
        assertGt(equityBefore, 0, "close starts with mark equity");

        vm.prank(issue363Slicer);
        perp.liquidateTaker(victimId, issue363Slicer, uint128(size));

        (, uint160 sqrtEnd,,) = perp.poolState();
        assertLt(uint256(sqrtEnd), uint256(sqrtStart), "sell walked down");
        if (sqrtEnd > uint160(sqrtMin)) {
            assertLt((uint256(sqrtEnd) - sqrtMin) * 1e6 / sqrtMin, 1000, "finished near the adverse edge");
        }
        uint256 received = (USDC.balanceOf(owner) - ownerBefore) + (USDC.balanceOf(issue363Slicer) - liqBefore);
        assertLt(received, uint256(equityBefore), "the close consumed equity");
        uint256 cost = uint256(equityBefore) - received;
        assertLe(cost, reserve, "adverse fill stays inside the close reserve");
    }

    /// @dev Negative mark equity scores a zero fee. A mildly favorable partial still reduces exposure.
    /// Subtracting the raw nominal fee from that negative equity fails `healthImproved`.
    function test_issue363_NegativeEquityPartialStillReducesExposure() public {
        uint256 victimId = _issue363OpenLong("issue363NegEquity");
        Position memory opened = perp.positions(victimId);
        uint256 entryCost = uint256(uint128(-opened.delta.amount1()));
        uint256 size = uint256(uint128(opened.delta.amount0()));
        updateBeacon((entryCost - uint256(opened.margin) - 1e6).fullMulDiv(Q96, size));
        _issue363MovePoolToMark(victimId);

        PositionPreview memory atMark = perp.previewPosition(victimId);
        assertLt(atMark.equity, 0, "underwater at the mark");
        (, uint256 sqrtMax) = perp.modules().priceImpact.sqrtPriceBounds(0, 0, 0, 0, atMark.markPrice);
        (, uint160 sqrtMark,,) = perp.poolState();
        uint128 slice = uint128(size / 5);
        uint256 nominal = uint256(slice).fullMulDiv(atMark.markPrice, Q96).fullMulDiv(perp.modules().fees.liqFee(), E6);
        Issue363HealthHarness health = new Issue363HealthHarness();
        uint256 snap = vm.snapshotState();
        bool found;
        for (uint256 i = 1; i <= 8; ++i) {
            vm.revertToState(snap);
            uint160 target = uint160(uint256(sqrtMark) + (sqrtMax - sqrtMark) * i / 8);
            _issue363MovePoolToward(target);
            PositionPreview memory before = perp.previewPosition(victimId);
            if (before.equity >= 0) continue;
            uint256 recipientBefore = USDC.balanceOf(issue363Slicer);
            vm.prank(issue363Slicer);
            try perp.liquidateTaker(victimId, issue363Slicer, slice) {
                if (USDC.balanceOf(issue363Slicer) != recipientBefore) continue;
                PositionPreview memory post = perp.previewPosition(victimId);
                if (post.equity >= 0) continue;
                bool cappedOk = health.healthImproved(before.equity, before.value, post.equity, post.value);
                bool nominalOk =
                    health.healthImproved(before.equity, before.value, post.equity - nominal.toInt256(), post.value);
                if (cappedOk && !nominalOk) found = true;
            } catch {}
            if (found) break;
        }
        assertTrue(found, "equity-capped score allows a partial the raw nominal score rejects");
        assertLt(perp.positions(victimId).delta.amount0(), opened.delta.amount0(), "exposure fell");
    }

    /// @dev Liquidates in `slice`-sized chunks until a partial is frozen, then closes the rest. A frozen slice
    /// must be `HealthNotImproved` and must not be skipped as if it had succeeded. Returns the liquidator's USDC
    /// reward and the drop in (insurance − badDebt).
    function _issue363SliceLiquidation(uint256 victimId, uint256 size, uint256 slice)
        internal
        returns (uint256 reward, int256 systemLoss)
    {
        int256 netBefore =
            int256(uint256(perp.feeFund().insurance)) - int256(uint256(perp.solvencyState().badDebt));
        uint256 balanceBefore = USDC.balanceOf(issue363Slicer);
        uint256 remaining = size;
        uint256 partials;
        while (slice < remaining) {
            vm.prank(issue363Slicer);
            try perp.liquidateTaker(victimId, issue363Slicer, uint128(slice)) {
                remaining -= slice;
                ++partials;
            } catch (bytes memory err) {
                assertEq(bytes4(err), Errors.HealthNotImproved.selector, "partial stopped for an unexpected reason");
                break;
            }
        }
        if (slice < size) assertGt(partials, 0, "split path must land at least one partial");
        issue363Partials = partials;
        vm.prank(issue363Slicer);
        perp.liquidateTaker(victimId, issue363Slicer, uint128(remaining));
        assertEq(perp.positionOwner(victimId), address(0), "victim fully liquidated");
        reward = USDC.balanceOf(issue363Slicer) - balanceBefore;
        systemLoss =
            netBefore - (int256(uint256(perp.feeFund().insurance)) - int256(uint256(perp.solvencyState().badDebt)));
    }

    /// @dev Deploy-style config (2% band/clamp, deploy fees, 10/7/4% taker ratios). A 24-perp long marked to
    /// ~0.85% health: partials improve health, full close through the pool is insolvent.
    function _issue363OpenExecutionInsolventVictim() internal returns (uint256 victimId) {
        victimId = _issue363OpenLong("issue363SplitLiq");
        Position memory pos = perp.positions(victimId);
        uint256 entryCost = uint256(uint128(-pos.delta.amount1()));
        uint256 size = uint256(uint128(pos.delta.amount0()));
        uint256 markUsd = (entryCost - pos.margin) * 1e6 / (size * 9915 / 10000);
        updateBeacon(markUsd * Q96 / 1e6);
        _issue363MovePoolToMark(victimId);
    }

    function _issue363OpenLongAtHealth(uint256 healthE6, bytes32 salt) internal returns (uint256 victimId) {
        victimId = _issue363OpenAtHealth(healthE6, salt, true);
    }

    /// @dev Longs hit `healthE6` by lowering the mark; shorts by raising it. A short passes a negative perp delta
    /// through the same thin-book open.
    function _issue363OpenAtHealth(uint256 healthE6, bytes32 salt, bool long) internal returns (uint256 victimId) {
        victimId = _issue363Open(salt, long);
        Position memory pos = perp.positions(victimId);
        int128 amt0 = pos.delta.amount0();
        uint256 size = amt0 < 0 ? uint256(uint128(-amt0)) : uint256(uint128(amt0));
        uint256 mark;
        if (long) {
            assertGt(amt0, 0, "long");
            uint256 entryCost = uint256(uint128(-pos.delta.amount1()));
            mark = (entryCost - pos.margin).fullMulDiv(Q96 * E6, size * (E6 - healthE6));
        } else {
            assertLt(amt0, 0, "short");
            assertGt(pos.delta.amount1(), 0, "short quote");
            uint256 proceeds = uint256(uint128(pos.delta.amount1()));
            mark = (uint256(pos.margin) + proceeds).fullMulDiv(Q96 * E6, size * (E6 + healthE6));
        }
        updateBeacon(mark);
        _issue363MovePoolToMark(victimId);
    }

    function _issue363OpenLong(bytes32 salt) internal returns (uint256 victimId) {
        victimId = _issue363Open(salt, true);
    }

    function _issue363Open(bytes32 salt, bool long) internal returns (uint256 victimId) {
        SettableMarginRatios ratios = new SettableMarginRatios();
        ratios.setTakerMarginRatios(0.1e6, 0.07e6, 0.04e6);
        Modules memory m = modules;
        m.marginRatios = ratios;
        m.pricing = new ProductionPricing(address(this), 0.02e18);
        m.priceImpact = new ProductionPriceImpact(address(this), 0.02e18);
        m.funding = new ProductionFunding(address(this), 0.05e18, 1e18);
        m.fees = new ProductionFees(
            address(this),
            100,
            1000,
            ProductionFees.LpFeeConfig({
                startFee: 5000,
                targetFee: 100,
                liquidityDecay: 15000000,
                volatilityScaler: 200000,
                maxFeeMultiplier: 1500000
            }),
            0.8e18,
            0.0125e18,
            0.45e18,
            5000
        );
        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), m, EMA_WINDOW, LATENCY, salt, openWithdrawalConfig()
            )
        );
        openThinBookMaker(10_000_000e6, 36870, 40950, 2e10);
        victimId = openThinBookTaker(150e6, long ? int256(24e6) : -int256(24e6));
    }

    function _issue363MovePoolToMark(uint256 victimId) internal {
        (, uint160 sqrtPrice,, uint128 liquidity) = perp.poolState();
        uint160 sqrtMark = uint160(perp.previewPosition(victimId).markPrice.mulSqrt(Q96));
        if (sqrtMark == sqrtPrice || liquidity == 0) return;
        // Selling moves the pool down; buying moves it up. The unsigned delta has no direction.
        uint256 abs0 = SqrtPriceMath.getAmount0Delta(sqrtMark, sqrtPrice, liquidity, false);
        int256 amt0 = sqrtMark < sqrtPrice ? -int256(abs0) : int256(abs0);
        if (amt0 == 0) return;
        openThinBookTaker(100_000e6, amt0);
    }

    function _healthE6(uint256 posId) internal view returns (uint256) {
        PositionPreview memory pv = perp.previewPosition(posId);
        if (pv.equity <= 0 || pv.value == 0) return 0;
        return uint256(pv.equity).fullMulDiv(E6, pv.value);
    }

    function _issue363CloseReserve(uint256 markPrice, uint256 perps, uint256 valAtMark, bool long)
        internal
        view
        returns (uint256)
    {
        if (perps == 0) return 0;
        Modules memory modules = perp.modules();
        (uint256 sqrtMin, uint256 sqrtMax) = modules.priceImpact.sqrtPriceBounds(0, 0, 0, 0, markPrice);
        int128 amount0 = long ? int128(uint128(perps)) : -int128(uint128(perps));
        return PerpLiquidationLogic.takerCloseReserve(
            amount0, valAtMark, sqrtMin, sqrtMax, modules.fees.maxSwapFee() + MAX_PROTOCOL_FEE
        );
    }

    /// @dev Smallest sqrt above `sqrtEnd` from which selling `size` into constant `liquidity` ends at `sqrtEnd`.
    function _sqrtStartForSell(uint160 sqrtEnd, uint160 sqrtHi, uint128 liquidity, uint256 size)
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

    function _issue363MovePoolToward(uint160 sqrtTarget) internal {
        (, uint160 sqrtPrice,, uint128 liquidity) = perp.poolState();
        if (sqrtTarget == sqrtPrice || liquidity == 0) return;
        uint256 abs0 = SqrtPriceMath.getAmount0Delta(sqrtTarget, sqrtPrice, liquidity, false);
        int256 amt0 = sqrtTarget < sqrtPrice ? -int256(abs0) : int256(abs0);
        if (amt0 == 0) return;
        openThinBookTaker(100_000e6, amt0);
    }
}
