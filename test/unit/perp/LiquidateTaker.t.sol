// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerp} from "src/interfaces/IPerp.sol";
import {PerpMock} from "test/mocks/PerpMock.sol";

import {Perp} from "src/Perp.sol";
import {IPriceImpact} from "src/interfaces/modules/IPriceImpact.sol";
import {IPricing} from "src/interfaces/modules/IPricing.sol";

import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import "src/libraries/Structs.sol";
import {FixedPointMathLib} from "solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "solady/src/utils/SafeCastLib.sol";
import {FlatFees, SettableFunding, SettableMarginRatios, WidePriceImpact} from "test/utils/PerpTestModules.sol";

import {PerpLiquidationLogic} from "src/libraries/PerpLiquidationLogic.sol";
import {PerpLogic} from "src/libraries/PerpLogic.sol";
import {TakerActionExpected} from "test/utils/TakerActionExpected.sol";
import {toBalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";

import {LiquidationTestBase, NarrowPriceImpact, SpotIndexPricing} from "test/utils/LiquidationTestBase.sol";

contract LiquidateTakerTest is LiquidationTestBase {
    using SafeCastLib for *;
    using SafeTransferLib for address;
    using FixedPointMathLib for *;

    struct RewardHaircut {
        uint256 fee;
        uint256 haircut;
        uint256 debt;
        uint256 total;
    }

    // Reverts

    function test_liquidateTaker_Reverts_PositionDoesNotExist() public {
        expectRevert_PositionDoesNotExist(
            users.liquidator, abi.encodeCall(perp.liquidateTaker, (posIds.taker2 + 1, users.liquidationFeeRecipient, 1))
        );
    }

    function test_liquidateTaker_Reverts_NonTakerPosition() public {
        vm.expectRevert(Errors.NonTakerPosition.selector);
        vm.prank(users.liquidator);
        perp.liquidateTaker(posIds.maker1, users.liquidationFeeRecipient, 1);
    }

    function test_liquidateTaker_Reverts_ZeroDelta() public {
        vm.expectRevert(Errors.ZeroDelta.selector);
        vm.prank(users.liquidator);
        perp.liquidateTaker(posIds.taker1, users.liquidationFeeRecipient, 0);
    }

    function test_liquidateTaker_Reverts_AmountTooLarge() public {
        uint128 perpAmount = fullTakerAmount(posIds.taker1) + 1;
        vm.expectRevert(Errors.MaxAmtExceeded.selector);
        vm.prank(users.liquidator);
        perp.liquidateTaker(posIds.taker1, users.liquidationFeeRecipient, perpAmount);
    }

    function test_liquidateTaker_Reverts_HealthEqualsLiquidationRatio() public {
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

    function test_liquidateTaker_Reverts_NegativeResidualMargin() public {
        (uint256 id, uint128 amount) = _zeroMarginPartial();
        PerpMock(address(perp)).setPositionMargin(id, perp.positions(id).margin - 1);
        vm.expectRevert(Errors.NegativeMargin.selector);
        vm.prank(users.liquidator);
        perp.liquidateTaker(id, users.liquidationFeeRecipient, amount);
    }

    function test_liquidateTaker_Reverts_NominalFeeKeepsDeadZone() public {
        uint256 victimId = _issue363OpenLongAtHealth(0.002e6);
        uint256 health = _healthE6(victimId);
        assertGt(health, 0);
        assertLt(health, 0.005e6, "below the 0.5% liquidation fee");

        uint256 size = uint256(uint128(perp.positions(victimId).delta.amount0()));
        vm.expectRevert(Errors.HealthNotImproved.selector);
        vm.prank(users.liquidator);
        perp.liquidateTaker(victimId, users.liquidationFeeRecipient, uint128(size / 100));
    }

    function test_liquidateTaker_Reverts_HealthNotImproved() public {
        moveIndexAndSettle(perp, INITIAL_INDEX * 11 / 20, 1 days);

        uint128 fullAmount = fullTakerAmount(posIds.taker1);

        vm.expectRevert(Errors.HealthNotImproved.selector);
        vm.prank(users.liquidator);
        perp.liquidateTaker(posIds.taker1, users.liquidationFeeRecipient, 1);

        vm.prank(users.liquidator);
        perp.liquidateTaker(posIds.taker1, users.liquidationFeeRecipient, fullAmount);

        Position memory taker1PosAfter = position(perp, posIds.taker1);
        assertEq(taker1PosAfter.delta.amount0(), 0);
        assertEq(taker1PosAfter.delta.amount1(), 0);
        assertEq(taker1PosAfter.margin, 0);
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
        vm.prank(address(marketGovernor));
        perp.setPriceImpactModule(narrowPriceImpact);

        moveIndexAndSettle(perp, INITIAL_INDEX * 11 / 20, 1 days);

        uint128 fullAmount = fullTakerAmount(posIds.taker1);
        vm.expectRevert(Errors.PriceImpactTooHigh.selector);
        vm.prank(users.liquidator);
        perp.liquidateTaker(posIds.taker1, users.liquidationFeeRecipient, fullAmount);

        uint128 partialAmount = fullAmount / 10;
        vm.prank(users.liquidator);
        perp.liquidateTaker(posIds.taker1, users.liquidationFeeRecipient, partialAmount);

        Position memory taker1PosAfter = position(perp, posIds.taker1);
        assertEq(taker1PosAfter.delta.amount0(), int128(fullAmount - partialAmount));
    }

    function test_liquidateTaker_SplitRewardsCannotIncreaseSystemLoss() public {
        uint256 victimId = _issue363OpenExecutionInsolventVictim();
        PositionPreview memory pv = perp.previewPosition(victimId);
        assertTrue(pv.liquidatable, "victim is liquidatable");
        assertGt(pv.equity, 0, "victim is solvent at the mark");
        uint256 size = uint256(uint128(perp.positions(victimId).delta.amount0()));
        uint256 snapshot = vm.snapshotState();

        (uint256 oneShotReward, int256 oneShotLoss) = _issue363SliceLiquidation(victimId, 0, 0);

        vm.revertToState(snapshot);
        // four 5% slices succeed before the freeze
        (uint256 splitReward, int256 splitLoss) = _issue363SliceLiquidation(victimId, uint128(size / 20), 4);

        vm.revertToState(snapshot);
        int256 largeNetBefore =
            int256(uint256(perp.feeFund().insurance)) - int256(uint256(perp.solvencyState().badDebt));
        uint256 largeBalanceBefore = USDC.balanceOf(users.liquidationFeeRecipient);
        // A 90% slice of this book reverts HealthNotImproved, so it cannot pay a reward. 20% is one
        // partial as large as the four 5% slices that still improve health.
        uint256 largeFirst = size / 5;
        vm.prank(users.liquidator);
        perp.liquidateTaker(victimId, users.liquidationFeeRecipient, uint128(largeFirst));
        uint128 largeRest = uint128(perp.positions(victimId).delta.amount0());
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
        SettableMarginRatios ratios = new SettableMarginRatios();
        ratios.setTakerMarginRatios(0.6e6, 0.55e6, 0.02e6);
        vm.prank(perp.governor());
        perp.setMarginRatiosModule(ratios);
        assertTrue(perp.previewPosition(posIds.taker2).liquidatable);
        _assertTerminalLiquidation(posIds.taker2, false);
    }

    function test_liquidateTaker_PartialImprovesAtFrozenMark() public {
        moveIndexAndSettle(perp, INITIAL_INDEX * 11 / 20, 4 hours);
        uint256 posId = posIds.taker1;
        Position memory before = perp.positions(posId);
        Cumulatives memory cumls = perp.cumulatives();
        (int256 funding, uint256 utilization, uint256 reserve) =
            TakerActionExpected.settlement(before, perp.takerDetails(posId), cumls);
        uint128 amount = uint128(before.delta.amount0()) / 10;
        SwapResult memory expected = TakerActionExpected.swap(
            perp, -int256(uint256(amount)), MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, PROTOCOL_FEE
        );
        BalanceDelta netDelta = before.delta + expected.delta;
        int256 marginBeforeFold = int256(uint256(before.margin)) - funding - int256(utilization) - expected.totalFeeAmt;
        int256 keptQuote = int256(before.delta.amount1()) * netDelta.amount0() / before.delta.amount0();
        int256 fold = int256(netDelta.amount1()) - keptQuote;
        assertLt(fold, 0, "slice realizes an entry-price loss");
        assertGt(marginBeforeFold + fold, 0, "fixture does not hit the margin cap on folding");
        netDelta = toBalanceDelta(netDelta.amount0(), int128(keptQuote));
        uint128 expectedMargin = uint256(marginBeforeFold + fold).toUint128();
        OpenInterest memory oi = perp.openInterest();
        oi.long -= amount;
        FundingState memory fundedBefore = perp.fundingState();
        int256 inventoryAfter = TakerActionExpected.inventoryAfter(perp, -int256(uint256(amount)));
        SolvencyState memory solvencyBefore = perp.solvencyState();
        FeeFund memory fundBefore = perp.feeFund();
        uint256 recipientBefore = USDC.balanceOf(users.liquidationFeeRecipient);
        uint256 ownerBefore = USDC.balanceOf(users.taker1);
        uint256 marketBefore = USDC.balanceOf(address(perp));

        PhysicalCapacity memory physical = _physicalAfterSwap(-int256(uint256(amount)));
        (int24 tickBefore,,,) = perp.poolState();
        vm.expectEmit(address(perp));
        emit IPerp.PhysicalCapacityUpdated(physical);
        vm.expectEmit(address(perp));
        emit IPerp.TicksCrossed(tickBefore, TakerActionExpected.tickAfter(perp, -int256(uint256(amount))), true);
        vm.expectEmit(address(perp));
        emit IPerp.OpenInterestUpdated(oi);
        if (reserve != 0) {
            vm.expectEmit(address(perp));
            emit IPerp.UtilizationReserveRealized(posId, reserve, 0, reserve);
        }
        vm.expectEmit(address(perp));
        emit IPerp.QuoteFolded(posId, fold);
        vm.expectEmit(address(perp));
        emit IPerp.SwapFeesRemovedFromMargin(
            expected.feeFundFeeAmt, solvencyBefore.totalMargin - uint128(expected.feeFundFeeAmt)
        );
        if (reserve != 0) {
            vm.expectEmit(address(perp));
            emit IPerp.UtilizationReserveRemovedFromMargin(
                reserve, solvencyBefore.totalMargin - uint128(expected.feeFundFeeAmt + reserve)
            );
        }
        vm.expectEmit(address(perp));
        emit IPerp.TakerAdjusted(
            posId, users.taker1, 0, expected, funding, utilization, netDelta, expectedMargin, cumls.fundingX96
        );
        vm.expectEmit(address(perp));
        emit IPerp.TakerLiquidated(posId, users.liquidationFeeRecipient, amount, 0);
        vm.expectEmit(address(perp));
        emit IPerp.MarginTransferred(0, solvencyBefore.totalMargin - uint128(expected.feeFundFeeAmt + reserve));
        vm.prank(users.liquidator);
        perp.liquidateTaker(posId, users.liquidationFeeRecipient, amount);

        assertEq(abi.encode(PerpMock(address(perp)).rawPhysicalCapacity()), abi.encode(physical));
        Position memory actual = perp.positions(posId);
        assertEq(abi.encode(actual), abi.encode(Position(netDelta, expectedMargin, cumls.fundingX96)));
        assertEq(
            abi.encode(perp.takerDetails(posId)),
            abi.encode(Taker(cumls.longUtilPaymentsX96, cumls.longReserveUtilPaymentsX96))
        );
        assertEq(perp.positionOwner(posId), users.taker1);
        assertEq(abi.encode(perp.openInterest()), abi.encode(oi));
        assertEq(perp.fundingState().baseX96, fundedBefore.baseX96 - int256(uint256(amount)) * int256(Q96));
        assertEq(perp.fundingState().inventoryX96, inventoryAfter);
        assertEq(perp.fundingState().makerLiquidity, fundedBefore.makerLiquidity);
        assertEq(USDC.balanceOf(users.liquidationFeeRecipient), recipientBefore, "close reserve leaves no reward");
        assertEq(USDC.balanceOf(users.taker1), ownerBefore, "partial liquidation pays no owner residual");
        assertEq(USDC.balanceOf(address(perp)), marketBefore);
        assertEq(perp.solvencyState().totalMargin, solvencyBefore.totalMargin - expected.feeFundFeeAmt - reserve);
        assertEq(perp.solvencyState().badDebt, 0);
        assertEq(perp.feeFund().protocolFees, fundBefore.protocolFees + expected.protocolFeeAmt);
        assertEq(perp.feeFund().creatorFees, fundBefore.creatorFees + expected.creatorFeeAmt);
        assertEq(perp.feeFund().insurance, fundBefore.insurance + expected.insuranceFeeAmt + reserve);
    }

    function test_liquidateTaker_LiquidationFeeUsesPreActionMarkPrice() public {
        IPricing spotIndexPricing = new SpotIndexPricing();
        vm.prank(address(marketGovernor));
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
        Perp highLiqFeePerp = createPerpWithLiqFee(1e6);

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
            100,
            1000,
            10000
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
        assertEq(highLiqFeePerp.solvencyState().badDebt, badDebtBefore, "reward did not mint bad debt");
        assertEq(paid, reward);
        assertEq(highLiqFeePerp.feeFund().insurance, insuranceBefore + expected.insuranceFeeAmt);
        assertEq(highLiqFeePerp.solvencyState().totalMargin, total - reward - expected.feeFundFeeAmt);
        assertEq(highLiqFeePerp.positionOwner(highLiqFeeTakerPosId), address(0));
    }

    function test_liquidateTaker_ExistingBadDebtHaircutsFundedReward() public {
        Perp highLiqFeePerp = createPerpWithLiqFee(1e6);
        openMaker(highLiqFeePerp, maker1Params());
        openMaker(highLiqFeePerp, maker2Params());

        uint256 thinId = openTaker(highLiqFeePerp, taker1Params());

        moveIndexAndSettle(highLiqFeePerp, INITIAL_INDEX * 1 / 2, 1 days);

        uint128 thinAmount = fullTakerAmount(highLiqFeePerp, thinId);
        vm.prank(users.liquidator);
        highLiqFeePerp.liquidateTaker(thinId, users.liquidationFeeRecipient, thinAmount);
        uint128 badDebt = highLiqFeePerp.solvencyState().badDebt;
        assertGt(badDebt, 0, "seed bad debt");

        updateBeacon(INITIAL_INDEX);
        highLiqFeePerp.touch();

        WidePriceImpact wide = new WidePriceImpact();
        vm.prank(address(marketGovernor));
        highLiqFeePerp.setPriceImpactModule(wide);

        OpenTakerParams memory solvent = taker1Params();
        solvent.holder = users.taker2;
        uint256 solventId = openTaker(highLiqFeePerp, solvent);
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
        assertEq(highLiqFeePerp.solvencyState().badDebt, e.debt);
        assertEq(highLiqFeePerp.solvencyState().totalMargin, e.total);
    }

    function test_issue363_PartialAboveCloseReservePaysNominal() public {
        uint256 victimId = _issue363OpenLongAtHealth(0.04e6);
        uint256 health = _healthE6(victimId);
        assertGt(health, 0.038e6, "above the long close reserve");
        assertLt(health, 0.07e6, "still liquidatable");

        uint256 size = uint256(uint128(perp.positions(victimId).delta.amount0()));
        uint128 slice = uint128(size / 10);
        PositionPreview memory before = perp.previewPosition(victimId);
        uint256 nominal = uint256(slice).fullMulDiv(before.markPrice, Q96).fullMulDiv(perp.modules().fees.liqFee(), E6);
        uint256 recipientBefore = USDC.balanceOf(users.liquidationFeeRecipient);

        vm.prank(users.liquidator);
        perp.liquidateTaker(victimId, users.liquidationFeeRecipient, slice);

        uint256 paid = USDC.balanceOf(users.liquidationFeeRecipient) - recipientBefore;
        assertEq(paid, nominal, "cap does not bind above the close reserve");

        PositionPreview memory post = perp.previewPosition(victimId);
        uint256 reserve = _issue363CloseReserve(
            post.markPrice, uint256(uint128(perp.positions(victimId).delta.amount0())), post.value, true
        );
        assertGe(post.equity, reserve.toInt256(), "remainder still covers its close");
    }

    function test_liquidateTaker_LongPartial_PaysOnlyEquityAboveCloseReserve() public {
        _assertPartialRewardCappedByReserve(true);
    }

    function test_issue363_NegativeEquityPartialStillReducesExposure() public {
        uint256 victimId = _issue363OpenLong();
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
        // a quarter of the way from the mark to the band's upper edge, the slice sells mildly above the mark
        _issue363MovePoolToward(uint160(uint256(sqrtMark) + (sqrtMax - sqrtMark) / 4));
        PositionPreview memory before = perp.previewPosition(victimId);
        uint256 recipientBefore = USDC.balanceOf(users.liquidationFeeRecipient);
        vm.prank(users.liquidator);
        perp.liquidateTaker(victimId, users.liquidationFeeRecipient, slice);

        assertEq(USDC.balanceOf(users.liquidationFeeRecipient), recipientBefore, "negative equity pays no fee");
        PositionPreview memory post = perp.previewPosition(victimId);
        assertLt(post.equity, 0, "the remainder stays underwater");
        assertTrue(
            PerpLiquidationLogic.healthImproved(before.equity, before.value, post.equity, post.value),
            "equity-capped score allows the partial"
        );
        assertFalse(
            PerpLiquidationLogic.healthImproved(
                before.equity, before.value, post.equity - nominal.toInt256(), post.value
            ),
            "raw nominal score rejects it"
        );
        assertEq(
            perp.positions(victimId).delta.amount0(),
            opened.delta.amount0() - int128(slice),
            "exposure fell by the slice"
        );
    }

    function test_liquidateTaker_PartialAcceptsZeroMargin() public {
        (uint256 id, uint128 amount) = _zeroMarginPartial();
        _assertPartialNoFold(id, amount);
        assertEq(perp.positions(id).margin, 0);
    }

    function test_liquidateTaker_PartialAboveEntryDoesNotFoldGain() public {
        openTaker(takerParams(users.taker1, 30e6, 0.8e6));
        SettableFunding fixedFunding = new SettableFunding();
        fixedFunding.setRate(2e19);
        FlatFees noReward = new FlatFees(100, 1000, 10000, 0, 0, 0);
        vm.prank(perp.governor());
        perp.setFundingModule(fixedFunding);
        vm.prank(perp.governor());
        perp.setFeesModule(noReward);
        skip(1 days);
        perp.touch();
        SettableMarginRatios ratios = installSettableMarginRatios();
        ratios.setTakerMarginRatios(0.6e6, 0.55e6, 0.02e6);
        assertGt(perp.previewPosition(posIds.taker1).pendingFunding, 0);
        Position memory pos = perp.positions(posIds.taker1);
        SwapResult memory slice = TakerActionExpected.swap(
            perp, -0.04e6, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, PROTOCOL_FEE, 100, 1000, 10000
        );
        int256 entryQuote = int256(pos.delta.amount1()) * 0.04e6 / pos.delta.amount0();
        assertGt(entryQuote + slice.delta.amount1(), 0, "the removed slice realizes a gain");
        _assertPartialNoFold(posIds.taker1, 0.04e6);
    }

    // Helpers

    function _rewardHaircut(Perp market, uint256 id) internal view returns (RewardHaircut memory e) {
        SolvencyState memory solvency = market.solvencyState();
        PositionPreview memory pv = market.previewPosition(id);
        Position memory pos = market.positions(id);
        SwapResult memory sr = TakerActionExpected.swap(
            market, -int256(pos.delta.amount0()), MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, PROTOCOL_FEE, 100, 1000, 10000
        );
        uint256 nonInsurance = sr.protocolFeeAmt + sr.creatorFeeAmt;
        uint256 swapHaircut = nonInsurance.fullMulDivUp(
                solvency.badDebt, uint256(solvency.totalMargin) + solvency.badDebt
            ).min(solvency.badDebt);
        e.debt = solvency.badDebt - swapHaircut;
        uint256 insuranceRepay = sr.insuranceFeeAmt.min(e.debt);
        e.debt -= insuranceRepay;
        uint256 reserveRepay = pv.pendingReserveUtil.min(e.debt);
        e.debt -= reserveRepay;
        e.total = solvency.totalMargin - (nonInsurance - swapHaircut + sr.insuranceFeeAmt - insuranceRepay)
            - (pv.pendingReserveUtil - reserveRepay);
        int256 equity = pv.settledMargin - sr.totalFeeAmt + pos.delta.amount1() + sr.delta.amount1();
        e.fee = PerpLogic.capLiqFee(pv.nominalLiqFee, equity);
        assertEq(equity, int256(e.fee), "only the funded fee pays out in this fixture");
        e.haircut = e.fee.fullMulDivUp(e.debt, e.total + e.debt).min(e.debt);
        e.debt -= e.haircut;
        e.total -= e.fee - e.haircut;
    }
}
