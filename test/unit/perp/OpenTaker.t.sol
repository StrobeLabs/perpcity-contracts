// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "../../../src/Perp.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {Vm} from "forge-std/Vm.sol";
import "../../../src/libraries/Constants.sol";
import "../../../src/libraries/Errors.sol";
import "../../../src/libraries/Events.sol";
import "../../../src/libraries/Structs.sol";
import {console2} from "forge-std/console2.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";

contract OpenTakerTest is Base {
    using SafeTransferLib for address;
    using FixedPointMathLib for *;
    using SafeCastLib for *;

    Perp public perp;
    Position public maker1;
    bytes32 internal constant RATES_AND_EMAS_REFRESHED_TOPIC =
        keccak256("RatesAndEmasRefreshed((int88,uint64,uint64,uint40,uint256),(uint128,uint128))");

    function setUp() public override {
        super.setUp();
        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, PERP_SALT, openWithdrawalConfig()
            )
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
        (uint24 initMrBefore, uint24 liqMrBefore, uint24 backstopMrBefore) = MARGIN_RATIOS.takerMarginRatios();
        Cumulatives memory cumlsBefore1 = cumulatives(perp);
        (uint24 creatorFee, uint24 insuranceFee, uint24 lpFee) = FEES.fees(0, PricePair(0, 0), PricePair(0, 0));

        // open taker 1
        uint256 gasBefore1 = gasleft();
        vm.prank(TAKER_1_OPENER);
        uint256 posId1 = perp.openTaker(taker1Params);
        uint256 gasAfter1 = gasleft();
        console2.log("openTaker 1 gas used", gasBefore1 - gasAfter1);

        // position details (taker 1)
        Position memory taker1 = position(perp, posId1);
        FeeAmts memory taker1FeeAmts = feeAmts(taker1, creatorFee, insuranceFee, lpFee);
        assertEq(perp.positionOwner(posId1), TAKER_1_HOLDER);
        assertEq(taker1.margin, TAKER_1_MARGIN - taker1FeeAmts.totalFee);
        assertEq(taker1.delta.amount0(), TAKER_1_PERP_DELTA);
        assertLt(taker1.delta.amount1(), 0);
        assertGe(taker1.lastCumlFundingX96, cumlsBefore1.fundingX96);
        assertEq(taker1.initMarginRatio, initMrBefore);
        assertEq(taker1.liqMarginRatio, liqMrBefore);
        assertEq(taker1.backstopMarginRatio, backstopMrBefore);

        // taker details (taker 1)
        Taker memory taker1Details = takerDetails(perp, posId1);
        assertGe(taker1Details.lastLongUtilPaymentsX96, cumlsBefore1.longUtilPaymentsX96);
        assertGe(taker1Details.lastShortUtilPaymentsX96, cumlsBefore1.shortUtilPaymentsX96);

        // perp last touch timestamp
        assertEq(perp.rates().lastTouch, block.timestamp);

        // perp state
        OpenInterest memory oi1 = perp.openInterest();
        assertEq(oi1.long, TAKER_1_PERP_DELTA.toUint256().toUint128());
        assertEq(oi1.short, 0);
        assertEq(perp.solvencyState().totalMargin, maker1.margin + taker1.margin + taker1FeeAmts.lpFee);
        FeeFund memory feeFund1 = perp.feeFund();
        assertEq(feeFund1.insurance, taker1FeeAmts.insuranceFee);
        assertEq(feeFund1.creatorFees, taker1FeeAmts.creatorFee);
        assertEq(feeFund1.protocolFees, taker1FeeAmts.protocolFee);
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
        assertEq(perp.positionOwner(posId2), TAKER_2_HOLDER);
        FeeAmts memory taker2FeeAmts = feeAmts(taker2, creatorFee, insuranceFee, lpFee);
        assertEq(taker2.margin, TAKER_2_MARGIN - taker2FeeAmts.totalFee);
        assertEq(taker2.delta.amount0(), TAKER_2_PERP_DELTA);
        assertGt(taker2.delta.amount1(), 0);
        assertGe(taker2.lastCumlFundingX96, cumlsBefore2.fundingX96);
        assertEq(taker2.initMarginRatio, initMrBefore);
        assertEq(taker2.liqMarginRatio, liqMrBefore);
        assertEq(taker2.backstopMarginRatio, backstopMrBefore);

        // taker details (taker 2)
        Taker memory taker2Details = takerDetails(perp, posId2);
        assertGe(taker2Details.lastLongUtilPaymentsX96, cumlsBefore2.longUtilPaymentsX96);
        assertGe(taker2Details.lastShortUtilPaymentsX96, cumlsBefore2.shortUtilPaymentsX96);

        // perp last touch timestamp
        assertEq(perp.rates().lastTouch, block.timestamp);

        // perp state
        OpenInterest memory oi2 = perp.openInterest();
        assertEq(oi2.long, TAKER_1_PERP_DELTA.abs().toUint128());
        assertEq(oi2.short, TAKER_2_PERP_DELTA.abs().toUint128());
        assertEq(
            perp.solvencyState().totalMargin,
            maker1.margin + taker1.margin + taker1FeeAmts.lpFee + taker2.margin + taker2FeeAmts.lpFee
        );
        FeeFund memory feeFund2 = perp.feeFund();
        assertEq(feeFund2.insurance, taker1FeeAmts.insuranceFee + taker2FeeAmts.insuranceFee);
        assertEq(feeFund2.creatorFees, taker1FeeAmts.creatorFee + taker2FeeAmts.creatorFee);
        assertEq(feeFund2.protocolFees, taker1FeeAmts.protocolFee + taker2FeeAmts.protocolFee);
        (,, uint256 ammPriceX96_2,) = perp.poolState();
        assertApproxEqRel(ammPriceX96_2, INITIAL_INDEX, 1); // 1 / (1e16) % delta
    }

    function test_openTaker_Reverts_DeadlineExpired() public {
        taker1Params.deadline = 0;
        vm.expectRevert(DeadlineExpired.selector);
        vm.prank(TAKER_1_OPENER);
        perp.openTaker(taker1Params);
        assertEq(perp.nextPosId(), 2);
    }

    function test_openTaker_DeadlineEqualsBlockTimestamp() public {
        taker1Params.deadline = uint64(block.timestamp);
        vm.prank(TAKER_1_OPENER);
        uint256 posId = perp.openTaker(taker1Params);
        assertEq(perp.positionOwner(posId), TAKER_1_HOLDER);
        assertEq(perp.nextPosId(), 3);
    }

    function test_openTaker_Reverts_MarginTooHigh() public {
        taker1Params.margin = uint128(type(int128).max) + 1;

        vm.expectRevert(MarginTooHigh.selector);
        vm.prank(TAKER_1_OPENER);
        perp.openTaker(taker1Params);
    }

    function test_openTaker_AfterIdle_StoresPreSwapEma() public {
        (,, uint256 ammPriceBefore,) = perp.poolState();

        vm.warp(block.timestamp + 30 days);
        taker1Params.deadline = uint64(block.timestamp + EXPIRE_AFTER);
        vm.recordLogs();

        vm.prank(TAKER_1_OPENER);
        perp.openTaker(taker1Params);

        (,, uint256 ammPriceAfter,) = perp.poolState();
        assertGt(ammPriceAfter, ammPriceBefore);

        PricePair memory refreshedEmas;
        Vm.Log[] memory entries = vm.getRecordedLogs();
        for (uint256 i = 0; i < entries.length; i++) {
            if (entries[i].topics[0] == RATES_AND_EMAS_REFRESHED_TOPIC) {
                (, refreshedEmas) = abi.decode(entries[i].data, (Rates, PricePair));
            }
        }

        assertEq(refreshedEmas.ammPrice, ammPriceBefore.toUint128());
        assertEq(refreshedEmas.index, uint128(INITIAL_INDEX));
    }

    function test_touch_AfterBeaconMove_AccruesUtilWithLastMark() public {
        vm.prank(TAKER_1_OPENER);
        perp.openTaker(taker1Params);

        Rates memory ratesBefore = perp.rates();
        Cumulatives memory cumlsBefore = cumulatives(perp);
        uint256 newIndex = INITIAL_INDEX * 2;

        updateBeacon(newIndex);
        skip(1 hours);
        perp.touch();

        Cumulatives memory cumlsAfter = cumulatives(perp);
        Rates memory ratesAfter = perp.rates();
        uint256 dtDays = uint256(1 hours).fullMulDiv(Q96, ONE_DAY);
        uint256 expectedLongUtilAccrued =
            ratesBefore.longUtilFeePerDay.mulWad(dtDays.fullMulDiv(ratesBefore.lastMark, Q96));
        uint256 currentMarkAccrued = ratesBefore.longUtilFeePerDay.mulWad(dtDays.fullMulDiv(ratesAfter.lastMark, Q96));

        assertEq(cumlsAfter.longUtilPaymentsX96 - cumlsBefore.longUtilPaymentsX96, expectedLongUtilAccrued);
        assertEq(cumlsAfter.shortUtilPaymentsX96 - cumlsBefore.shortUtilPaymentsX96, expectedLongUtilAccrued);
        assertGt(ratesAfter.lastMark, ratesBefore.lastMark);
        assertGt(currentMarkAccrued, expectedLongUtilAccrued);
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

    /// @dev Gas-griefing regression: capacity-exceeding opens must be rejected before the
    /// PoolManager swap runs (auditor PoC: ~119k gas for the post-swap revert vs ~53k early).
    /// The absolute bound sits halfway between the measured post-fix and pre-fix costs.
    function test_openTaker_UtilizationRevertSkipsSwapGas() public {
        // a successful open first, so the revert below runs against realistic warm state
        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        perp.openTaker(taker1Params);

        // capacity-exceeding open on the same market
        taker2Params.perpDelta = -(perp.capacity().short.toInt256() + 1);
        deal(USDC, TAKER_2_OPENER, TAKER_2_MARGIN);
        vm.stopPrank();
        vm.startPrank(TAKER_2_OPENER);
        USDC.safeApprove(address(perp), TAKER_2_MARGIN);
        uint256 gasBefore = gasleft();
        try perp.openTaker(taker2Params) {
            revert("should have reverted");
        } catch {}
        uint256 revertGas = gasBefore - gasleft();
        vm.stopPrank();

        // measured: ~59k post-fix (pre-accrue exit) vs ~126k pre-fix (full swap path);
        // 90k sits between with ~2x headroom on both sides
        assertLt(revertGas, 90_000, "utilization revert skips the swap path");
    }

    function test_openTaker_Reverts_LongUtilizationExceeded() public {
        // move price down so the long wont move price past top of maker range
        vm.prank(TAKER_2_OPENER);
        perp.openTaker(taker2Params);

        uint128 longCap = perp.capacity().long;
        taker1Params.perpDelta = longCap.toInt256() + 1;

        vm.expectRevert(LongUtilizationExceeded.selector);
        vm.prank(TAKER_1_OPENER);
        perp.openTaker(taker1Params);
    }

    function test_openTaker_Reverts_ShortUtilizationExceeded() public {
        // move price up so the short wont move price past bottom of maker range
        vm.prank(TAKER_1_OPENER);
        perp.openTaker(taker1Params);

        uint128 shortCap = perp.capacity().short;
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
