// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "../../../src/Perp.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "../../../src/libraries/Constants.sol";
import "../../../src/libraries/Errors.sol";
import "../../../src/libraries/Structs.sol";
import {console2} from "forge-std/console2.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {FlatFees} from "../../utils/PerpTestModules.sol";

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
        assertGt(USDC.balanceOf(LIQUIDATION_FEE_RECIPIENT), liquidationFeeRecipientBalanceBefore);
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

    /// @dev H-06 follow-up: a fee-insolvent full maker liquidation still converts (no NegativeMargin
    /// revert), but bad debt is no longer recognized on cash-only equity at conversion — booking it
    /// there ignores the perp leg's value, over-socializing debt the leg may cover while forgiving
    /// quote debt the owner could reclaim by closing. Instead the shortfall folds into the preserved
    /// quote leg, and the follow-up taker liquidation realizes the perp leg and settles true equity.
    function test_liquidateMaker_FullConversionDefersBadDebtToTakerLiquidation() public {
        Perp highLiqFeePerp = deployPerpWithLiqFee(2e6, "maker-full-insolvent");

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

        uint128 badDebtBefore = highLiqFeePerp.solvencyState().badDebt;

        vm.prank(LIQUIDATOR);
        highLiqFeePerp.liquidateMaker(
            highLiqFeeMakerPosId, LIQUIDATION_FEE_RECIPIENT, fullMakerLiquidity(highLiqFeePerp, highLiqFeeMakerPosId)
        );

        Position memory convertedPos = position(highLiqFeePerp, highLiqFeeMakerPosId);
        Maker memory makerAfter = makerDetails(highLiqFeePerp, highLiqFeeMakerPosId);

        assertEq(makerAfter.liquidity, 0);
        assertTrue(convertedPos.delta.amount0() != 0);
        assertTrue(convertedPos.delta.amount1() != 0); // fee shortfall folded into the preserved quote leg
        assertEq(convertedPos.margin, 0);
        (uint24 takerInit,,) = MARGIN_RATIOS.takerMarginRatios();
        assertEq(convertedPos.initMarginRatio, takerInit);
        assertEq(highLiqFeePerp.solvencyState().badDebt, badDebtBefore, "no bad debt booked at conversion");

        vm.prank(LIQUIDATOR);
        highLiqFeePerp.liquidateTaker(
            highLiqFeeMakerPosId, LIQUIDATION_FEE_RECIPIENT, int256(convertedPos.delta.amount0()).abs().toUint128()
        );

        assertGt(highLiqFeePerp.solvencyState().badDebt, badDebtBefore, "full close settles realized bad debt");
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
}
