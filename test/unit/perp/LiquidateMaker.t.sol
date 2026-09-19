// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "../../../src/Perp.sol";
import {Vm} from "forge-std/Vm.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "../../../src/libraries/Constants.sol";
import "../../../src/libraries/Errors.sol";
import "../../../src/libraries/Events.sol";
import "../../../src/libraries/Structs.sol";
import {console2} from "forge-std/console2.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {FlatFees, FlatMarginRatios} from "../../utils/PerpTestModules.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {LiquidityAmounts as LiqAmts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";

contract LiquidateMakerTest is Base {
    using SafeTransferLib for address;
    using SafeCastLib for *;
    using FixedPointMathLib for *;

    Perp public perp;
    uint256 public makerPos1Id;
    uint256 public makerPos2Id;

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
        makerPos2Id = perp.openMaker(maker2Params);
        vm.stopPrank();
    }

    function test_liquidateMaker_ConvertsToTaker() public {
        uint256 liquidationFeeRecipientBalanceBefore = USDC.balanceOf(LIQUIDATION_FEE_RECIPIENT);

        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        perp.openTaker(taker1Params);
        vm.stopPrank();

        updateBeacon(INITIAL_INDEX * 3 / 2);
        perp.touch();

        skip(1 hours);
        perp.touch();

        skip(1 weeks);
        perp.touch();

        vm.prank(LIQUIDATOR);
        perp.liquidateMaker(makerPos1Id, LIQUIDATION_FEE_RECIPIENT, fullMakerLiquidity(makerPos1Id));

        Position memory maker1PosAfter = position(perp, makerPos1Id);
        Maker memory maker1After = makerDetails(perp, makerPos1Id);
        Taker memory taker1After = takerDetails(perp, makerPos1Id);
        assertEq(maker1After.liquidity, 0);
        assertTrue(maker1PosAfter.delta.amount0() != 0);
        assertTrue(maker1PosAfter.delta.amount1() != 0);
        assertTrue(taker1After.lastLongUtilPaymentsX96 != 0 || taker1After.lastShortUtilPaymentsX96 != 0);
        assertGt(USDC.balanceOf(LIQUIDATION_FEE_RECIPIENT), liquidationFeeRecipientBalanceBefore);
        uint128 badDebtAfter = perp.solvencyState().badDebt;
        assertEq(badDebtAfter, 0);
    }

    function test_liquidateMaker_PreservesResidualUsdWithoutBadDebt() public {
        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        perp.openTaker(taker1Params);
        vm.stopPrank();

        updateBeacon(INITIAL_INDEX * 3 / 2);
        perp.touch();

        skip(1 hours);
        perp.touch();

        skip(1 weeks);
        perp.touch();

        uint80 insuranceBefore = perp.feeFund().insurance;
        uint128 badDebtBefore = perp.solvencyState().badDebt;

        vm.prank(LIQUIDATOR);
        perp.liquidateMaker(makerPos1Id, LIQUIDATION_FEE_RECIPIENT, fullMakerLiquidity(makerPos1Id));

        Position memory maker1PosAfter = position(perp, makerPos1Id);
        assertEq(perp.feeFund().insurance, insuranceBefore);
        assertEq(perp.solvencyState().badDebt, badDebtBefore);
        assertGt(maker1PosAfter.margin, 0);
        assertTrue(maker1PosAfter.delta.amount0() != 0);
        assertTrue(maker1PosAfter.delta.amount1() != 0);
    }

    function test_liquidateMaker_Partial() public {
        uint256 liquidationFeeRecipientBalanceBefore = USDC.balanceOf(LIQUIDATION_FEE_RECIPIENT);

        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        perp.openTaker(taker1Params);
        vm.stopPrank();

        updateBeacon(INITIAL_INDEX * 3 / 2);
        perp.touch();

        skip(1 hours);
        perp.touch();

        skip(1 weeks);
        perp.touch();

        Position memory maker1PosBefore = position(perp, makerPos1Id);
        Maker memory maker1Before = makerDetails(perp, makerPos1Id);
        Capacity memory capBefore = perp.capacity();
        uint128 liquidityAmount = maker1Before.liquidity / 10;

        vm.prank(LIQUIDATOR);
        perp.liquidateMaker(makerPos1Id, LIQUIDATION_FEE_RECIPIENT, liquidityAmount);

        Position memory maker1PosAfter = position(perp, makerPos1Id);
        Maker memory maker1After = makerDetails(perp, makerPos1Id);
        Capacity memory capAfter = perp.capacity();
        assertEq(maker1After.liquidity, maker1Before.liquidity - liquidityAmount);
        assertLt(maker1PosAfter.margin, maker1PosBefore.margin);
        assertLt(capAfter.long, capBefore.long);
        assertLt(capAfter.short, capBefore.short);
        uint256 paid = USDC.balanceOf(LIQUIDATION_FEE_RECIPIENT) - liquidationFeeRecipientBalanceBefore;
        assertGt(paid, 0);
        assertEq(perp.positionOwner(makerPos1Id), MAKER_1_HOLDER);
    }

    function test_liquidateMaker_PartialSucceedsWhenFullCloseExceedsCapacity() public {
        uint128 longCap = perp.capacity().long;
        taker1Params.perpDelta = longCap.toInt256() * 3 / 5;

        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        perp.openTaker(taker1Params);
        vm.stopPrank();

        updateBeacon(INITIAL_INDEX * 5 / 4);
        perp.touch();

        skip(1 hours);
        perp.touch();

        skip(1 weeks);
        perp.touch();

        uint128 fullAmount = fullMakerLiquidity(makerPos1Id);
        vm.expectRevert(LongUtilizationExceeded.selector);
        vm.prank(LIQUIDATOR);
        perp.liquidateMaker(makerPos1Id, LIQUIDATION_FEE_RECIPIENT, fullAmount);

        uint128 partialAmount = fullAmount / 100;
        vm.prank(LIQUIDATOR);
        perp.liquidateMaker(makerPos1Id, LIQUIDATION_FEE_RECIPIENT, partialAmount);

        Maker memory maker1After = makerDetails(perp, makerPos1Id);
        assertEq(maker1After.liquidity, fullAmount - partialAmount);
    }

    function test_liquidateMaker_Reverts_PositionDoesNotExist() public {
        vm.expectRevert(PositionDoesNotExist.selector);
        vm.prank(LIQUIDATOR);
        perp.liquidateMaker(makerPos2Id + 1, LIQUIDATION_FEE_RECIPIENT, 1);
    }

    function test_liquidateMaker_Reverts_NonMakerPosition() public {
        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        uint256 taker1PosId = perp.openTaker(taker1Params);
        vm.stopPrank();

        vm.expectRevert(NonMakerPosition.selector);
        vm.prank(LIQUIDATOR);
        perp.liquidateMaker(taker1PosId, LIQUIDATION_FEE_RECIPIENT, 1);
    }

    function test_liquidateMaker_Reverts_NotLiquidatable() public {
        uint128 liquidityAmount = fullMakerLiquidity(makerPos1Id);
        vm.expectRevert(NotLiquidatable.selector);
        vm.prank(LIQUIDATOR);
        perp.liquidateMaker(makerPos1Id, LIQUIDATION_FEE_RECIPIENT, liquidityAmount);
    }

    function test_liquidateMaker_IncludesLiquidationFeeInEligibility() public {
        Perp highLiqFeePerp = deployPerpWithLiqFee(1e6, "maker-high-liq-fee");

        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(highLiqFeePerp), MAKER_1_MARGIN);
        uint256 highLiqFeeMakerPosId = highLiqFeePerp.openMaker(maker1Params);
        vm.stopPrank();

        vm.prank(LIQUIDATOR);
        highLiqFeePerp.liquidateMaker(
            highLiqFeeMakerPosId,
            LIQUIDATION_FEE_RECIPIENT,
            fullMakerLiquidity(highLiqFeePerp, highLiqFeeMakerPosId) / 2
        );
    }

    function test_liquidateMaker_Conversion_CapsFeeAtMarkedEquity() public {
        Perp highLiqFeePerp = deployPerpWithLiqFee(1e6, "maker-conv-cap");

        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(highLiqFeePerp), MAKER_1_MARGIN);
        uint256 highLiqFeeMakerPosId = highLiqFeePerp.openMaker(maker1Params);
        vm.stopPrank();

        deal(USDC, MAKER_2_OPENER, MAKER_2_MARGIN);
        vm.startPrank(MAKER_2_OPENER);
        USDC.safeApprove(address(highLiqFeePerp), MAKER_2_MARGIN);
        highLiqFeePerp.openMaker(maker2Params);
        vm.stopPrank();

        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(highLiqFeePerp), TAKER_1_MARGIN);
        highLiqFeePerp.openTaker(taker1Params);
        vm.stopPrank();

        // a healthy maker's value never exceeds its equity, so the 100% fee only outruns what the position can
        // pay once a mark move against its uncovered short has marked its equity below its value
        updateBeacon(INITIAL_INDEX * 5 / 2);

        PositionPreview memory before = highLiqFeePerp.previewPosition(highLiqFeeMakerPosId);
        assertGt(before.nominalLiqFee, 0);
        assertLt(before.nominalLiqFee, before.value, "nominal excludes the residual taker value");
        assertLt(
            before.equity, before.nominalLiqFee.toInt256(), "marked equity must sit below nominal for the cap to bind"
        );

        uint128 badDebtBefore = highLiqFeePerp.solvencyState().badDebt;
        uint80 insuranceBefore = highLiqFeePerp.feeFund().insurance;
        uint256 recipientBefore = USDC.balanceOf(LIQUIDATION_FEE_RECIPIENT);

        vm.recordLogs();
        vm.prank(LIQUIDATOR);
        highLiqFeePerp.liquidateMaker(
            highLiqFeeMakerPosId, LIQUIDATION_FEE_RECIPIENT, fullMakerLiquidity(highLiqFeePerp, highLiqFeeMakerPosId)
        );
        uint256 eventFee = _liqFeeFromLogs(address(highLiqFeePerp), vm.getRecordedLogs(), MakerLiquidated.selector);

        Position memory convertedPos = position(highLiqFeePerp, highLiqFeeMakerPosId);
        Maker memory makerAfter = makerDetails(highLiqFeePerp, highLiqFeeMakerPosId);
        assertEq(makerAfter.liquidity, 0);
        assertTrue(convertedPos.delta.amount0() != 0, "converted, not true-closed");
        assertEq(highLiqFeePerp.solvencyState().badDebt, badDebtBefore, "no bad debt booked at conversion");
        assertEq(highLiqFeePerp.feeFund().insurance, insuranceBefore, "reward did not consume insurance");

        uint256 paid = USDC.balanceOf(LIQUIDATION_FEE_RECIPIENT) - recipientBefore;
        assertEq(eventFee, paid);
        assertLt(paid, before.nominalLiqFee, "paid less than notional-based nominal");
        assertGt(paid, 0);

        PositionPreview memory afterPv = highLiqFeePerp.previewPosition(highLiqFeeMakerPosId);
        assertEq(afterPv.equity, 0, "cap exhausts leftover marked equity of both legs");

        assertTrue(afterPv.liquidatable, "zero-equity convert is taker-liquidatable");
        vm.prank(LIQUIDATOR);
        highLiqFeePerp.liquidateTaker(
            highLiqFeeMakerPosId, LIQUIDATION_FEE_RECIPIENT, int256(convertedPos.delta.amount0()).abs().toUint128()
        );
        assertEq(highLiqFeePerp.positionOwner(highLiqFeeMakerPosId), address(0));
    }

    function test_liquidateMaker_TrueClose_CapsFeeAtCashEquity() public {
        Perp highLiqFeePerp = deployPerpWithLiqFee(2e6, "maker-true-close");

        OpenMakerParams memory belowRange = maker1Params;
        belowRange.tickLower = 36000;
        belowRange.tickUpper = 36990;
        belowRange.liquidity = 220_000_000;

        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(highLiqFeePerp), MAKER_1_MARGIN);
        uint256 posId = highLiqFeePerp.openMaker(belowRange);
        vm.stopPrank();

        PositionPreview memory before = highLiqFeePerp.previewPosition(posId);
        assertTrue(before.liquidatable);
        uint256 recipientBefore = USDC.balanceOf(LIQUIDATION_FEE_RECIPIENT);
        uint256 ownerBefore = USDC.balanceOf(MAKER_1_HOLDER);
        uint128 badDebtBefore = highLiqFeePerp.solvencyState().badDebt;

        vm.recordLogs();
        vm.prank(LIQUIDATOR);
        highLiqFeePerp.liquidateMaker(posId, LIQUIDATION_FEE_RECIPIENT, fullMakerLiquidity(highLiqFeePerp, posId));
        uint256 eventFee = _liqFeeFromLogs(address(highLiqFeePerp), vm.getRecordedLogs(), MakerLiquidated.selector);

        uint256 paid = USDC.balanceOf(LIQUIDATION_FEE_RECIPIENT) - recipientBefore;
        uint256 ownerPaid = USDC.balanceOf(MAKER_1_HOLDER) - ownerBefore;
        assertEq(eventFee, paid);
        assertEq(highLiqFeePerp.positionOwner(posId), address(0), "true close burns the position");
        assertEq(highLiqFeePerp.solvencyState().badDebt, badDebtBefore);
        assertLt(paid, before.nominalLiqFee);
        assertGt(paid, 0);
        assertEq(ownerPaid, 0, "cap takes remaining cash");
    }

    function test_liquidateMaker_Reverts_ZeroLiquidityAmount() public {
        vm.expectRevert(ZeroLiquidity.selector);
        vm.prank(LIQUIDATOR);
        perp.liquidateMaker(makerPos1Id, LIQUIDATION_FEE_RECIPIENT, 0);
    }

    function test_liquidateMaker_Reverts_AmountTooLarge() public {
        uint128 liquidityAmount = fullMakerLiquidity(makerPos1Id) + 1;
        vm.expectRevert(MaxAmtExceeded.selector);
        vm.prank(LIQUIDATOR);
        perp.liquidateMaker(makerPos1Id, LIQUIDATION_FEE_RECIPIENT, liquidityAmount);
    }

    function test_liquidateMaker_Reverts_NegativeResidualMargin() public {
        uint128 longCap = perp.capacity().long;
        taker1Params.perpDelta = longCap.toInt256() * 3 / 5;

        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        perp.openTaker(taker1Params);
        vm.stopPrank();

        updateBeacon(INITIAL_INDEX * 3 / 2);
        perp.touch();

        skip(1 hours);
        perp.touch();

        skip(2 weeks);
        perp.touch();

        uint128 liquidityAmount = fullMakerLiquidity(makerPos1Id) / 100;
        vm.expectRevert(NegativeMargin.selector);
        vm.prank(LIQUIDATOR);
        perp.liquidateMaker(makerPos1Id, LIQUIDATION_FEE_RECIPIENT, liquidityAmount);
    }

    function test_liquidateMaker_Reverts_LongUtilizationExceeded() public {
        uint128 longCap = perp.capacity().long;
        taker1Params.perpDelta = longCap.toInt256() * 3 / 5;

        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        perp.openTaker(taker1Params);
        vm.stopPrank();

        updateBeacon(INITIAL_INDEX * 3 / 2);
        perp.touch();

        skip(1 hours);
        perp.touch();

        skip(2 weeks);
        perp.touch();

        uint128 liquidityAmount = fullMakerLiquidity(makerPos1Id);

        vm.expectRevert(LongUtilizationExceeded.selector);
        vm.prank(LIQUIDATOR);
        perp.liquidateMaker(makerPos1Id, LIQUIDATION_FEE_RECIPIENT, liquidityAmount);
    }

    function test_liquidateMaker_Reverts_ShortUtilizationExceeded() public {
        uint128 shortCap = perp.capacity().short;
        taker2Params.perpDelta = -shortCap.toInt256() * 3 / 5;

        deal(USDC, TAKER_2_OPENER, TAKER_2_MARGIN);
        vm.startPrank(TAKER_2_OPENER);
        USDC.safeApprove(address(perp), TAKER_2_MARGIN);
        perp.openTaker(taker2Params);
        vm.stopPrank();

        updateBeacon(INITIAL_INDEX * 1 / 2);
        perp.touch();

        skip(1 hours);
        perp.touch();

        skip(2 weeks);
        perp.touch();

        uint128 liquidityAmount = fullMakerLiquidity(makerPos1Id);

        vm.expectRevert(ShortUtilizationExceeded.selector);
        vm.prank(LIQUIDATOR);
        perp.liquidateMaker(makerPos1Id, LIQUIDATION_FEE_RECIPIENT, liquidityAmount);
    }

    function test_liquidateMaker_SplitFeesTelescope_LongResidual() public {
        _openLongResidualLiquidatableMaker();

        _assertSplitFeesTelescope(makerPos1Id, _shares([10, 10, 0, 0]));
        _assertSplitFeesTelescope(makerPos1Id, _shares([5, 5, 5, 5]));
        // ends in a conversion
        _assertSplitFeesTelescope(makerPos1Id, _shares([30, 70, 0, 0]));
    }

    function test_liquidateMaker_SplitFeesTelescope_ShortResidual() public {
        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        perp.openTaker(taker1Params);
        vm.stopPrank();

        // the long taker leaves the maker an uncovered short residual; funding erodes it to liquidatable
        updateBeacon(INITIAL_INDEX * 3 / 2);
        perp.touch();

        uint128 liquidity = fullMakerLiquidity(makerPos1Id);
        vm.prank(MAKER_1_HOLDER);
        perp.adjustMaker(
            AdjustMakerParams({
                posId: makerPos1Id,
                marginDelta: 0,
                liquidityDelta: -int128(liquidity * 7 / 10),
                amt0Limit: 0,
                amt1Limit: 0,
                deadline: EXPIRE_AFTER
            })
        );

        _erodeUntilHealthBelow(makerPos1Id, 0.4e6, 1 hours);

        Position memory shortPos = position(perp, makerPos1Id);
        Maker memory shortMaker = makerDetails(perp, makerPos1Id);
        (, uint160 sqrtAmmPrice,,) = perp.poolState();
        (uint256 rangePerps, uint256 rangeUsd) = LiqAmts.getAmountsForLiquidity(
            sqrtAmmPrice,
            TickMath.getSqrtPriceAtTick(shortMaker.tickLower),
            TickMath.getSqrtPriceAtTick(shortMaker.tickUpper),
            shortMaker.liquidity
        );
        assertGt(shortPos.delta.amount0().abs(), rangePerps, "short residual must be uncovered");
        uint256 markPrice = perp.previewPosition(makerPos1Id).markPrice;
        uint256 rangeValue = rangePerps.fullMulDiv(markPrice, Q96) + rangeUsd;
        uint256 uncoveredValue = shortPos.delta.amount0().abs().zeroFloorSub(rangePerps).fullMulDiv(markPrice, Q96);
        assertLt(uncoveredValue, rangeValue, "range inventory must initially determine maker value");
        assertGt(uncoveredValue * 2, rangeValue, "uncovered short must dominate after the first half-removal");

        _assertSplitFeesTelescope(makerPos1Id, _shares([50, 50, 0, 0]));
        _assertSplitFeesTelescope(makerPos1Id, _shares([30, 30, 40, 0]));
    }

    function test_liquidateMaker_SplitFeesTelescope_CapacityConstrained() public {
        _openLongResidualLiquidatableMaker();

        // Maker 2 withdraws enough liquidity that only partial maker 1 removals fit.
        Maker memory maker1 = makerDetails(perp, makerPos1Id);
        Maker memory maker2 = makerDetails(perp, makerPos2Id);
        uint128 headroom = perp.capacity().short - perp.openInterest().short;
        uint128 targetHeadroom = maker1.capacity.short / 2;
        uint128 maker2Removal =
            uint128(uint256(maker2.liquidity) * (headroom - targetHeadroom) / maker2.capacity.short) + 1;
        vm.prank(MAKER_2_HOLDER);
        perp.adjustMaker(
            AdjustMakerParams({
                posId: makerPos2Id,
                marginDelta: 0,
                liquidityDelta: -int128(maker2Removal),
                amt0Limit: 0,
                amt1Limit: 0,
                deadline: EXPIRE_AFTER
            })
        );

        uint128 fullAmount = fullMakerLiquidity(makerPos1Id);
        vm.expectRevert(ShortUtilizationExceeded.selector);
        vm.prank(LIQUIDATOR);
        perp.liquidateMaker(makerPos1Id, LIQUIDATION_FEE_RECIPIENT, fullAmount);

        _assertSplitFeesTelescope(makerPos1Id, _shares([10, 10, 0, 0]));
        _assertSplitFeesTelescope(makerPos1Id, _shares([5, 5, 5, 5]));
    }

    function test_liquidateMaker_SplitFeesDoNotChargeAmount0RoundingLoss() public {
        _openLongResidualLiquidatableMaker();

        FlatMarginRatios highMakerLiq = new FlatMarginRatios(1e6, 0.999999e6, 0.8e6, 0.1e6, 0.05e6, 0.02e6);
        vm.prank(address(marketGovernor));
        perp.setMarginRatiosModule(highMakerLiq);
        updateBeacon(MAX_INDEX_X96);
        assertTrue(perp.previewPosition(makerPos1Id).liquidatable, "high-mark maker must be liquidatable");

        Maker memory maker = makerDetails(perp, makerPos1Id);
        (, uint160 sqrtAmmPrice,,) = perp.poolState();
        uint160 sqrtPl = TickMath.getSqrtPriceAtTick(maker.tickLower);
        uint160 sqrtPu = TickMath.getSqrtPriceAtTick(maker.tickUpper);
        uint128 splitLiquidity;
        uint256 splitPerps;
        uint256 oneShotPerps;
        for (uint128 candidate = 10_000_000; candidate < 10_001_000; ++candidate) {
            (splitPerps,) = LiqAmts.getAmountsForLiquidity(sqrtAmmPrice, sqrtPl, sqrtPu, candidate);
            (oneShotPerps,) = LiqAmts.getAmountsForLiquidity(sqrtAmmPrice, sqrtPl, sqrtPu, candidate * 2);
            if (oneShotPerps == splitPerps * 2 + 1) {
                splitLiquidity = candidate;
                break;
            }
        }
        assertGt(splitLiquidity, 0, "no amount0-rounding counterexample found");
        assertEq(oneShotPerps, splitPerps * 2 + 1, "setup must lose one perp atom only when split");

        uint256 snapshot = vm.snapshotState();
        uint256 splitFee = _liquidateMakerFee(makerPos1Id, splitLiquidity);
        splitFee += _liquidateMakerFee(makerPos1Id, splitLiquidity);
        vm.revertToState(snapshot);

        uint256 oneShotFee = _liquidateMakerFee(makerPos1Id, splitLiquidity * 2);
        vm.revertToState(snapshot);

        assertLe(splitFee, oneShotFee + FEE_ROUNDING_TOLERANCE_PER_CALL * 2, "split fee charged pool-rounding PnL loss");
    }

    /// @dev Maker fee plus the converted residual's taker fee charges the whole value once.
    function test_liquidateMaker_ResidualFeeChargedOnceAcrossConversion() public {
        // deep liquidity keeps the residual's forced close cheap enough to pay its full fee
        OpenMakerParams memory deepParams = maker2Params;
        deepParams.liquidity = 700_000_000;
        deepParams.margin = 1000e6;
        deal(USDC, MAKER_2_OPENER, deepParams.margin);
        vm.startPrank(MAKER_2_OPENER);
        USDC.safeApprove(address(perp), deepParams.margin);
        perp.openMaker(deepParams);
        vm.stopPrank();

        taker1Params.perpDelta = 2e6;
        taker1Params.margin = 30e6;
        taker1Params.maxTotalFee = boundUSwapFee(taker1Params.perpDelta);
        deal(USDC, TAKER_1_OPENER, taker1Params.margin);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), taker1Params.margin);
        perp.openTaker(taker1Params);
        vm.stopPrank();

        // low enough that the converted residual is liquidatable, high enough that it can pay its fee
        updateBeacon(INITIAL_INDEX * 3 / 2);
        perp.touch();
        _erodeUntilEquityBelow(makerPos1Id, 2.2e6, 10 minutes);

        PositionPreview memory makerBefore = perp.previewPosition(makerPos1Id);
        uint256 makerFee = _liquidateMakerFee(makerPos1Id, fullMakerLiquidity(makerPos1Id));
        assertEq(makerFee, makerBefore.nominalLiqFee, "maker fee is the preview's uncapped nominal");

        PositionPreview memory takerBefore = perp.previewPosition(makerPos1Id);
        assertFalse(takerBefore.isMaker, "converted");
        assertTrue(takerBefore.liquidatable, "residual is liquidatable as a taker");
        Position memory converted = position(perp, makerPos1Id);
        vm.recordLogs();
        vm.prank(LIQUIDATOR);
        perp.liquidateTaker(makerPos1Id, LIQUIDATION_FEE_RECIPIENT, int256(converted.delta.amount0()).abs().toUint128());
        uint256 takerFee = _liqFeeFromLogs(address(perp), vm.getRecordedLogs(), TakerLiquidated.selector);
        assertEq(takerFee, takerBefore.nominalLiqFee, "taker fee is the preview's uncapped nominal");
        assertEq(perp.positionOwner(makerPos1Id), address(0));

        assertApproxEqAbs(
            makerFee + takerFee,
            makerBefore.value.fullMulDiv(FEES.LIQ_FEE(), E6),
            FEE_ROUNDING_TOLERANCE_PER_CALL * 2,
            "residual value is charged exactly once"
        );
    }

    /// @dev Each fee multiplication floors independently, allowing at most one fee atom of drift per call.
    uint256 internal constant FEE_ROUNDING_TOLERANCE_PER_CALL = 1;

    /// @dev Compares split and one-shot removal from the same snapshot.
    function _assertSplitFeesTelescope(uint256 posId, uint256[] memory sharesPct) internal {
        uint128 liquidity = fullMakerLiquidity(posId);
        uint256 snapshot = vm.snapshotState();

        uint256 splitTotal;
        uint128 liquidityRemoved;
        for (uint256 i; i < sharesPct.length; ++i) {
            uint128 amount = uint128(uint256(liquidity) * sharesPct[i] / 100);
            liquidityRemoved += amount;
            splitTotal += _liquidateMakerFee(posId, amount);
        }
        vm.revertToState(snapshot);

        uint256 oneShot = _liquidateMakerFee(posId, liquidityRemoved);
        vm.revertToState(snapshot);

        assertLe(
            splitTotal, oneShot + sharesPct.length * FEE_ROUNDING_TOLERANCE_PER_CALL, "split fees exceed one-shot fee"
        );
    }

    function _liquidateMakerFee(uint256 posId, uint128 liquidityAmount) internal returns (uint256 fee) {
        vm.recordLogs();
        vm.prank(LIQUIDATOR);
        perp.liquidateMaker(posId, LIQUIDATION_FEE_RECIPIENT, liquidityAmount);
        return _liqFeeFromLogs(address(perp), vm.getRecordedLogs(), MakerLiquidated.selector);
    }

    /// @dev Creates a liquidatable maker with a long residual and remaining USD inventory.
    function _openLongResidualLiquidatableMaker() internal {
        taker2Params.perpDelta = -1e6;
        deal(USDC, TAKER_2_OPENER, TAKER_2_MARGIN);
        vm.startPrank(TAKER_2_OPENER);
        USDC.safeApprove(address(perp), TAKER_2_MARGIN);
        perp.openTaker(taker2Params);
        vm.stopPrank();

        uint128 liquidity = fullMakerLiquidity(makerPos1Id);
        vm.prank(MAKER_1_HOLDER);
        perp.adjustMaker(
            AdjustMakerParams({
                posId: makerPos1Id,
                marginDelta: 0,
                liquidityDelta: -int128(liquidity * 85 / 100),
                amt0Limit: 0,
                amt1Limit: 0,
                deadline: EXPIRE_AFTER
            })
        );
        assertGt(position(perp, makerPos1Id).delta.amount0(), 0, "long residual");

        // past the threshold so every partial in a split stays eligible
        updateBeacon(INITIAL_INDEX / 2);
        perp.touch();
        _erodeUntilHealthBelow(makerPos1Id, 0.85e6, 1 hours);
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

    function fullMakerLiquidity(uint256 posId) internal view returns (uint128) {
        return makerDetails(perp, posId).liquidity;
    }

    function fullMakerLiquidity(Perp targetPerp, uint256 posId) internal view returns (uint128) {
        return makerDetails(targetPerp, posId).liquidity;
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
