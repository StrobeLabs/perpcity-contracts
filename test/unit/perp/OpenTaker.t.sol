// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "../../../src/Perp.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "../../../src/libraries/Constants.sol";
import "../../../src/libraries/Errors.sol";
import "../../../src/libraries/SharedStructs.sol";
import {console2} from "forge-std/console2.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";

contract OpenTakerTest is Base {
    using SafeTransferLib for address;
    using FixedPointMathLib for *;
    using SafeCastLib for *;

    Perp public perp;
    Position public maker1;

    function setUp() public override {
        super.setUp();
        perp = Perp(
            PERP_FACTORY.createPerp(PERP_OWNER, PERP_NAME, PERP_SYMBOL, PERP_TOKEN_URI, modules, EMA_WINDOW, PERP_SALT)
        );

        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(perp), MAKER_1_MARGIN);
        uint256 makerPosId = perp.openMaker(maker1Params);
        vm.stopPrank();
        maker1 = position(perp, makerPosId);

        deal(USDC, MAKER_2_OPENER, MAKER_2_MARGIN);
        vm.prank(MAKER_2_OPENER);
        USDC.safeApprove(address(perp), MAKER_2_MARGIN);

        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.prank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);

        deal(USDC, TAKER_2_OPENER, TAKER_2_MARGIN);
        vm.prank(TAKER_2_OPENER);
        USDC.safeApprove(address(perp), TAKER_2_MARGIN);
    }

    function test_openTaker() public {
        (, uint24 liqMrBefore, uint24 backstopMrBefore) = MARGIN_RATIOS.takerMarginRatios();
        Cumulatives memory cumlsBefore1 = cumulatives(perp);
        (uint24 creatorFee, uint24 insuranceFee, uint24 lpFee) = FEES.fees();

        // open taker 1
        uint256 gasBefore1 = gasleft();
        vm.prank(TAKER_1_OPENER);
        uint256 posId1 = perp.openTaker(taker1Params);
        uint256 gasAfter1 = gasleft();
        console2.log("openTaker 1 gas used", gasBefore1 - gasAfter1);

        // position details (taker 1)
        Position memory taker1 = position(perp, posId1);
        FeeAmts memory taker1FeeAmts = feeAmts(taker1, creatorFee, insuranceFee, lpFee);
        assertEq(perp.ownerOf(posId1), TAKER_1_HOLDER);
        assertEq(taker1.margin, TAKER_1_MARGIN - taker1FeeAmts.totalFee);
        assertEq(taker1.delta.amount0(), TAKER_1_PERP_DELTA);
        assertLt(taker1.delta.amount1(), 0);
        assertGe(taker1.lastCumlFundingX96, cumlsBefore1.fundingX96);
        assertEq(taker1.liqMarginRatio, liqMrBefore);
        assertEq(taker1.backstopMarginRatio, backstopMrBefore);

        // taker details (taker 1)
        Taker memory taker1Details = takerDetails(perp, posId1);
        assertGe(taker1Details.lastLongUtilPaymentsX96, cumlsBefore1.longUtilPaymentsX96);
        assertGe(taker1Details.lastShortUtilPaymentsX96, cumlsBefore1.shortUtilPaymentsX96);

        // perp last touch timestamp
        (,,, uint40 lastTouch1) = perp.rates();
        assertEq(lastTouch1, block.timestamp);

        // perp state
        (uint128 longOi1, uint128 shortOi1) = perp.openInterest();
        assertEq(longOi1, TAKER_1_PERP_DELTA.toUint256().toUint128());
        assertEq(shortOi1, 0);
        (, uint128 totalMargin1) = perp.solvencyState();
        assertEq(totalMargin1, maker1.margin + taker1.margin + taker1FeeAmts.lpFee);
        (uint80 insurance1, uint80 creatorFees1, uint80 protocolFees1) = perp.feeFund();
        assertEq(insurance1, taker1FeeAmts.insuranceFee);
        assertEq(creatorFees1, taker1FeeAmts.creatorFee);
        assertEq(protocolFees1, taker1FeeAmts.protocolFee);
        (,, uint256 ammPriceX96_1,) = perp.poolState();
        assertGt(ammPriceX96_1, INITIAL_INDEX);

        Cumulatives memory cumlsBefore2 = cumulatives(perp);

        // open taker 2
        uint256 gasBefore2 = gasleft();
        vm.prank(TAKER_2_OPENER);
        uint256 posId2 = perp.openTaker(taker2Params);
        uint256 gasAfter2 = gasleft();
        console2.log("openTaker 2 gas used", gasBefore2 - gasAfter2);

        // position details (taker 2)
        Position memory taker2 = position(perp, posId2);
        assertEq(perp.ownerOf(posId2), TAKER_2_HOLDER);
        FeeAmts memory taker2FeeAmts = feeAmts(taker2, creatorFee, insuranceFee, lpFee);
        assertEq(taker2.margin, TAKER_2_MARGIN - taker2FeeAmts.totalFee);
        assertEq(taker2.delta.amount0(), TAKER_2_PERP_DELTA);
        assertGt(taker2.delta.amount1(), 0);
        assertGe(taker2.lastCumlFundingX96, cumlsBefore2.fundingX96);
        assertEq(taker2.liqMarginRatio, liqMrBefore);
        assertEq(taker2.backstopMarginRatio, backstopMrBefore);

        // taker details (taker 2)
        Taker memory taker2Details = takerDetails(perp, posId2);
        assertGe(taker2Details.lastLongUtilPaymentsX96, cumlsBefore2.longUtilPaymentsX96);
        assertGe(taker2Details.lastShortUtilPaymentsX96, cumlsBefore2.shortUtilPaymentsX96);

        // perp last touch timestamp
        (,,, uint40 lastTouch2) = perp.rates();
        assertEq(lastTouch2, block.timestamp);

        // perp state
        (uint128 longOi2, uint128 shortOi2) = perp.openInterest();
        assertEq(longOi2, TAKER_1_PERP_DELTA.abs().toUint128());
        assertEq(shortOi2, TAKER_2_PERP_DELTA.abs().toUint128());
        (, uint128 totalMargin2) = perp.solvencyState();
        assertEq(
            totalMargin2, maker1.margin + taker1.margin + taker1FeeAmts.lpFee + taker2.margin + taker2FeeAmts.lpFee
        );
        (uint80 insurance2, uint80 creatorFees2, uint80 protocolFees2) = perp.feeFund();
        assertEq(insurance2, taker1FeeAmts.insuranceFee + taker2FeeAmts.insuranceFee);
        assertEq(creatorFees2, taker1FeeAmts.creatorFee + taker2FeeAmts.creatorFee);
        assertEq(protocolFees2, taker1FeeAmts.protocolFee + taker2FeeAmts.protocolFee);
        (,, uint256 ammPriceX96_2,) = perp.poolState();
        assertApproxEqRel(ammPriceX96_2, INITIAL_INDEX, 1); // 1 / (1e16) % delta
    }

    function test_openTaker_Reverts_MarginTooLow() public {
        taker1Params.margin = MIN_OPENING_MARGIN - 1;

        vm.expectRevert(MarginTooLow.selector);
        vm.prank(TAKER_1_OPENER);
        perp.openTaker(taker1Params);

        taker2Params.margin = MIN_OPENING_MARGIN - 1;

        vm.expectRevert(MarginTooLow.selector);
        vm.prank(TAKER_2_OPENER);
        perp.openTaker(taker2Params);
    }

    function test_openTaker_Reverts_NetMarginTooLowAfterFees() public {
        taker1Params.margin = MIN_OPENING_MARGIN;

        vm.expectRevert(MarginTooLow.selector);
        vm.prank(TAKER_1_OPENER);
        perp.openTaker(taker1Params);
    }

    function test_openTaker_Reverts_ZeroDelta() public {
        taker1Params.perpDelta = 0;

        vm.expectRevert(ZeroDelta.selector);
        vm.prank(TAKER_1_OPENER);
        perp.openTaker(taker1Params);
    }

    function test_openTaker_Reverts_MaxAmtExceeded() public {
        taker1Params.amt1Limit = 0;

        vm.expectRevert(MaxAmtExceeded.selector);
        vm.prank(TAKER_1_OPENER);
        perp.openTaker(taker1Params);
    }

    function test_openTaker_Reverts_MinAmtUnmet() public {
        taker2Params.amt1Limit = type(uint256).max;

        vm.expectRevert(MinAmtUnmet.selector);
        vm.prank(TAKER_2_OPENER);
        perp.openTaker(taker2Params);
    }

    function test_openTaker_Reverts_PriceImpactTooHigh() public {
        vm.prank(MAKER_2_OPENER);
        perp.openMaker(maker2Params);

        taker1Params.perpDelta = 1.75e6; // 1.75 perps

        vm.expectRevert(PriceImpactTooHigh.selector);
        vm.prank(TAKER_1_OPENER);
        perp.openTaker(taker1Params);

        taker2Params.perpDelta = -1.75e6; // -1.75 perps

        vm.expectRevert(PriceImpactTooHigh.selector);
        vm.prank(TAKER_2_OPENER);
        perp.openTaker(taker2Params);
    }

    function test_openTaker_Reverts_LongUtilizationExceeded() public {
        // move price down so the long wont move price past top of maker range
        vm.prank(TAKER_2_OPENER);
        perp.openTaker(taker2Params);

        (, uint128 longCap) = perp.capacity();
        taker1Params.perpDelta = longCap.toInt256() + 1;

        vm.expectRevert(LongUtilizationExceeded.selector);
        vm.prank(TAKER_1_OPENER);
        perp.openTaker(taker1Params);
    }

    function test_openTaker_Reverts_ShortUtilizationExceeded() public {
        // move price up so the short wont move price past bottom of maker range
        vm.prank(TAKER_1_OPENER);
        perp.openTaker(taker1Params);

        (, uint128 shortCap) = perp.capacity();
        taker2Params.perpDelta = -shortCap.toInt256() - 1;

        vm.expectRevert(ShortUtilizationExceeded.selector);
        vm.prank(TAKER_2_OPENER);
        perp.openTaker(taker2Params);
    }

    function test_openTaker_Reverts_MarginRatioTooLow() public {
        vm.prank(MAKER_2_OPENER);
        perp.openMaker(maker2Params);

        taker1Params.margin = MIN_OPENING_MARGIN + 1e6;
        taker1Params.perpDelta = 1.25e6; // 1.25 perps

        vm.expectRevert(MarginRatioTooLow.selector);
        vm.prank(TAKER_1_OPENER);
        perp.openTaker(taker1Params);

        taker2Params.margin = MIN_OPENING_MARGIN + 1e6;
        taker2Params.perpDelta = -1.25e6; // -1.25 perps

        vm.expectRevert(MarginRatioTooLow.selector);
        vm.prank(TAKER_2_OPENER);
        perp.openTaker(taker2Params);
    }
}
