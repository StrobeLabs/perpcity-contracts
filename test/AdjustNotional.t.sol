// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerpManager} from "../../src/interfaces/IPerpManager.sol";
import {IMarginRatios} from "../../src/interfaces/modules/IMarginRatios.sol";
import {MAX_SQRT_PRICE_X96, SCALE_1E6} from "../../src/libraries/Constants.sol";
import {PerpManagerTestBase} from "./base/PerpManagerTestBase.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {ERC721} from "solady/tokens/ERC721.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "solady/utils/SafeCastLib.sol";

contract AdjustNotionalTest is PerpManagerTestBase {
    using FixedPointMathLib for *;
    using SafeCastLib for *;

    function testFuzz_AdjustNotional(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs,
        OpenTakerInputs memory openTakerInputs,
        int256 usdDelta,
        bool deltaGroup
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);
        IPerpManager.Position memory makerPos = openMakerPositionAroundCurrentPrice(openMakerInputs, perpId);

        (IPerpManager.OpenTakerPositionParams memory openTakerParams, uint256 totalFees) =
            genOpenTakerParams(perpId, openTakerInputs, makerPos);
        mintAndApprove(openTakerInputs.caller, openTakerParams.margin + totalFees);

        vm.prank(openTakerInputs.caller);
        uint256 posId = perpManager.openTakerPos(perpId, openTakerParams);

        (IPerpManager.AdjustNotionalParams memory params,) =
            genAdjustNotionalParams(posId, usdDelta, makerPos, deltaGroup);

        // Capture state before
        IPerpManager.Position memory positionBefore = pos(posId);
        (uint128 longOIBefore, uint128 shortOIBefore) = perpManager.takerOpenInterest(perpId);

        vm.prank(openTakerInputs.holder);
        perpManager.adjustNotional(params);

        // Capture state after
        IPerpManager.Position memory positionAfter = pos(posId);
        (uint128 longOIAfter, uint128 shortOIAfter) = perpManager.takerOpenInterest(perpId);

        // Calculate the actual perp delta from position change
        int256 actualPerpDelta = positionAfter.entryPerpDelta - positionBefore.entryPerpDelta;

        // Position identity unchanged
        assertEq(PoolId.unwrap(positionAfter.perpId), PoolId.unwrap(positionBefore.perpId));

        // entryUsdDelta changed by params.usdDelta
        assertEq(positionAfter.entryUsdDelta, positionBefore.entryUsdDelta + params.usdDelta);

        // perpDelta direction matches usdDelta direction (buy increases perp, sell decreases)
        // usdDelta < 0 means buy (spend USD to get perp), so perpDelta > 0
        // usdDelta > 0 means sell (sell perp to get USD), so perpDelta < 0
        if (params.usdDelta < 0) assertGt(actualPerpDelta, 0);
        else assertLt(actualPerpDelta, 0);

        // marginRatios unchanged
        assertEq(positionAfter.marginRatios.min, positionBefore.marginRatios.min);
        assertEq(positionAfter.marginRatios.max, positionBefore.marginRatios.max);

        // makerDetails unchanged (all zeros for taker positions)
        assertEq(positionAfter.makerDetails.unlockTimestamp, positionBefore.makerDetails.unlockTimestamp);
        assertEq(positionAfter.makerDetails.tickLower, positionBefore.makerDetails.tickLower);
        assertEq(positionAfter.makerDetails.tickUpper, positionBefore.makerDetails.tickUpper);
        assertEq(positionAfter.makerDetails.liquidity, positionBefore.makerDetails.liquidity);
        assertEq(
            positionAfter.makerDetails.entryCumlFundingBelowX96, positionBefore.makerDetails.entryCumlFundingBelowX96
        );
        assertEq(
            positionAfter.makerDetails.entryCumlFundingWithinX96, positionBefore.makerDetails.entryCumlFundingWithinX96
        );
        assertEq(
            positionAfter.makerDetails.entryCumlFundingDivSqrtPWithinX96,
            positionBefore.makerDetails.entryCumlFundingDivSqrtPWithinX96
        );

        // Open interest changes depend on both position direction and trade direction
        int256 longOIChange = longOIAfter.toInt256() - longOIBefore.toInt256();
        int256 shortOIChange = shortOIAfter.toInt256() - shortOIBefore.toInt256();

        // Net OI change should match actual perp delta direction
        // Buying (actualPerpDelta > 0): either increases longOI or decreases shortOI
        // Selling (actualPerpDelta < 0): either decreases longOI or increases shortOI
        if (actualPerpDelta > 0) {
            // Bought perp: either longOI increased or shortOI decreased
            assertEq(longOIChange - shortOIChange, actualPerpDelta);
        } else {
            // Sold perp: either longOI decreased or shortOI increased
            assertEq(shortOIChange - longOIChange, -actualPerpDelta);
        }

        // Note: The contract validates margin ratios on adjustNotional and reverts if invalid.
        // Since the call succeeded, we know the margin ratio is valid per the contract's logic.
        // We test the revert cases explicitly in _TooLow and _TooHigh tests.
    }

    function testFuzz_AdjustNotional_Reverts_TokenDoesNotExist(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs,
        OpenTakerInputs memory openTakerInputs,
        int256 usdDelta,
        bool deltaGroup,
        uint256 invalidPosId
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);
        IPerpManager.Position memory makerPos = openMakerPositionAroundCurrentPrice(openMakerInputs, perpId);

        (IPerpManager.OpenTakerPositionParams memory openTakerParams, uint256 totalFees) =
            genOpenTakerParams(perpId, openTakerInputs, makerPos);
        mintAndApprove(openTakerInputs.caller, openTakerParams.margin + totalFees);

        vm.prank(openTakerInputs.caller);
        uint256 posId = perpManager.openTakerPos(perpId, openTakerParams);

        (IPerpManager.AdjustNotionalParams memory params,) =
            genAdjustNotionalParams(posId, usdDelta, makerPos, deltaGroup);

        params.posId = invalidPosId;
        vm.assume(invalidPosId > posId);

        vm.expectRevert(ERC721.TokenDoesNotExist.selector);
        vm.prank(openTakerInputs.holder);
        perpManager.adjustNotional(params);
    }

    function testFuzz_AdjustNotional_Reverts_InvalidCaller(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs,
        OpenTakerInputs memory openTakerInputs,
        int256 usdDelta,
        bool deltaGroup,
        address caller
    ) public {
        vm.assume(caller != openTakerInputs.holder);
        vm.assume(caller != address(0));

        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);
        IPerpManager.Position memory makerPos = openMakerPositionAroundCurrentPrice(openMakerInputs, perpId);

        (IPerpManager.OpenTakerPositionParams memory openTakerParams, uint256 totalFees) =
            genOpenTakerParams(perpId, openTakerInputs, makerPos);
        mintAndApprove(openTakerInputs.caller, openTakerParams.margin + totalFees);

        vm.prank(openTakerInputs.caller);
        uint256 posId = perpManager.openTakerPos(perpId, openTakerParams);

        (IPerpManager.AdjustNotionalParams memory params,) =
            genAdjustNotionalParams(posId, usdDelta, makerPos, deltaGroup);

        vm.expectRevert(IPerpManager.InvalidCaller.selector);
        vm.prank(caller);
        perpManager.adjustNotional(params);
    }

    function testFuzz_AdjustNotional_Reverts_MakerNotAllowed(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);
        openMakerPositionAroundCurrentPrice(openMakerInputs, perpId);

        uint256 makerPosId = 1; // First position created

        IPerpManager.AdjustNotionalParams memory params =
            IPerpManager.AdjustNotionalParams({posId: makerPosId, usdDelta: 1e6, perpLimit: type(uint128).max});

        vm.expectRevert(IPerpManager.MakerNotAllowed.selector);
        vm.prank(openMakerInputs.holder);
        perpManager.adjustNotional(params);
    }

    function testFuzz_AdjustNotional_Reverts_ZeroDelta_UsdDelta(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs,
        OpenTakerInputs memory openTakerInputs
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);
        IPerpManager.Position memory makerPos = openMakerPositionAroundCurrentPrice(openMakerInputs, perpId);

        (IPerpManager.OpenTakerPositionParams memory openTakerParams, uint256 totalFees) =
            genOpenTakerParams(perpId, openTakerInputs, makerPos);
        mintAndApprove(openTakerInputs.caller, openTakerParams.margin + totalFees);

        vm.prank(openTakerInputs.caller);
        uint256 posId = perpManager.openTakerPos(perpId, openTakerParams);

        IPerpManager.AdjustNotionalParams memory params =
            IPerpManager.AdjustNotionalParams({posId: posId, usdDelta: 0, perpLimit: type(uint128).max});

        vm.expectRevert(IPerpManager.ZeroDelta.selector);
        vm.prank(openTakerInputs.holder);
        perpManager.adjustNotional(params);
    }

    function testFuzz_AdjustNotional_Reverts_ZeroDelta_SmallSwapAmount(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs,
        OpenTakerInputs memory openTakerInputs
    ) public {
        // Set price to maximum (1000 USD per perp) to make small USD amounts round to 0 perp delta
        // At MAX_SQRT_PRICE: 1 USD buys 0.001 perp, so 1 wei USD buys ~0 perp (rounds to 0)
        perpInputs.startingSqrtPriceX96 = MAX_SQRT_PRICE_X96;

        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);
        IPerpManager.Position memory makerPos = openMakerPositionAroundCurrentPrice(openMakerInputs, perpId);

        (IPerpManager.OpenTakerPositionParams memory openTakerParams, uint256 totalFees) =
            genOpenTakerParams(perpId, openTakerInputs, makerPos);
        mintAndApprove(openTakerInputs.caller, openTakerParams.margin + totalFees);

        vm.prank(openTakerInputs.caller);
        uint256 posId = perpManager.openTakerPos(perpId, openTakerParams);

        // Use a very small negative usdDelta (-1 wei) to buy
        // At high prices, spending 1 wei of USD yields 0 perp due to rounding
        // This triggers ZeroDelta because swapPerpDelta will be 0
        IPerpManager.AdjustNotionalParams memory params =
            IPerpManager.AdjustNotionalParams({posId: posId, usdDelta: -1, perpLimit: 0});

        vm.expectRevert(IPerpManager.ZeroDelta.selector);
        vm.prank(openTakerInputs.holder);
        perpManager.adjustNotional(params);
    }

    function testFuzz_AdjustNotional_Reverts_CouldNotFullyFill(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs,
        OpenTakerInputs memory openTakerInputs,
        bool deltaGroup
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);
        IPerpManager.Position memory makerPos = openMakerPositionAroundCurrentPrice(openMakerInputs, perpId);

        (IPerpManager.OpenTakerPositionParams memory openTakerParams, uint256 totalFees) =
            genOpenTakerParams(perpId, openTakerInputs, makerPos);
        mintAndApprove(openTakerInputs.caller, openTakerParams.margin + totalFees);

        vm.prank(openTakerInputs.caller);
        uint256 posId = perpManager.openTakerPos(perpId, openTakerParams);

        // Request usdDelta that exceeds available liquidity
        // maxTakerNotional(perpId, makerPos, true) = max buy capacity (for going long)
        // maxTakerNotional(perpId, makerPos, false) = max sell capacity (for going short)
        // usdDelta < 0 means buy (going more long), usdDelta > 0 means sell (going more short)
        uint256 maxBuyNotional = maxTakerNotional(perpId, makerPos, true);
        uint256 maxSellNotional = maxTakerNotional(perpId, makerPos, false);

        int256 excessiveDelta;
        if (deltaGroup) {
            // Try to buy more than available (negative usdDelta = buy)
            // Need sufficient liquidity to avoid ZeroDelta error
            vm.assume(maxBuyNotional >= 1e6);
            vm.assume(maxBuyNotional < uint256(type(int256).max) - 1e6);
            excessiveDelta = -(maxBuyNotional.toInt256() + 1e6);
        } else {
            // Try to sell more than available (positive usdDelta = sell)
            // Need sufficient liquidity to avoid ZeroDelta error
            vm.assume(maxSellNotional >= 1e6);
            vm.assume(maxSellNotional < uint256(type(int256).max) - 1e6);
            excessiveDelta = maxSellNotional.toInt256() + 1e6;
        }

        IPerpManager.AdjustNotionalParams memory params = IPerpManager.AdjustNotionalParams({
            posId: posId, usdDelta: excessiveDelta, perpLimit: excessiveDelta < 0 ? 0 : type(uint128).max
        });

        vm.expectRevert(IPerpManager.CouldNotFullyFill.selector);
        vm.prank(openTakerInputs.holder);
        perpManager.adjustNotional(params);
    }

    function testFuzz_AdjustNotional_Reverts_InvalidMarginRatio_TooLow(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs,
        OpenTakerInputs memory openTakerInputs
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);
        IPerpManager.Position memory makerPos = openMakerPositionAroundCurrentPrice(openMakerInputs, perpId);

        (IPerpManager.OpenTakerPositionParams memory openTakerParams, uint256 totalFees) =
            genOpenTakerParams(perpId, openTakerInputs, makerPos);
        mintAndApprove(openTakerInputs.caller, openTakerParams.margin + totalFees);

        vm.prank(openTakerInputs.caller);
        uint256 posId = perpManager.openTakerPos(perpId, openTakerParams);

        IPerpManager.Position memory position = pos(posId);
        bool currentlyLong = position.entryPerpDelta > 0;

        (,,, int256 netMargin,, uint256 notional) = perpManager.quoteClosePosition(posId);
        IMarginRatios.MarginRatios memory mrs = IMarginRatios(marginRatios).marginRatios(config(perpId), false);

        // To get margin ratio below min, we need to increase notional (increase exposure)
        // margin_ratio = netMargin / notional, so increasing notional decreases margin ratio
        // Calculate notional that would push margin ratio just below min
        uint256 minNotionalForTooLow = netMargin.toUint256().fullMulDivUp(SCALE_1E6, mrs.min - 1);
        vm.assume(minNotionalForTooLow > notional);

        int256 requiredNotionalIncrease = (minNotionalForTooLow - notional).toInt256();

        // To increase exposure (increase notional):
        // - If long: buy more (negative usdDelta)
        // - If short: sell more (positive usdDelta)
        int256 targetUsdDelta = currentlyLong ? -requiredNotionalIncrease : requiredNotionalIncrease;

        // Ensure the delta is within liquidity bounds and large enough to not trigger ZeroDelta
        int256 maxDelta = maxTakerNotional(perpId, makerPos, false).toInt256();
        int256 minDelta = -maxTakerNotional(perpId, makerPos, true).toInt256();
        vm.assume(targetUsdDelta >= minDelta && targetUsdDelta <= maxDelta);
        // Ensure delta is large enough to produce non-zero perp delta
        vm.assume(targetUsdDelta.abs() >= 1e6);

        IPerpManager.AdjustNotionalParams memory params = IPerpManager.AdjustNotionalParams({
            posId: posId, usdDelta: targetUsdDelta, perpLimit: targetUsdDelta < 0 ? 0 : type(uint128).max
        });

        vm.expectRevert(IPerpManager.InvalidMarginRatio.selector);
        vm.prank(openTakerInputs.holder);
        perpManager.adjustNotional(params);
    }

    function testFuzz_AdjustNotional_Reverts_InvalidMarginRatio_TooHigh(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs,
        OpenTakerInputs memory openTakerInputs
    ) public {
        // Set margin ratio close to max (190% when max is 200%) to make it easier to exceed
        openTakerInputs.marginRatio = 1900000; // 190%

        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);
        IPerpManager.Position memory makerPos = openMakerPositionAroundCurrentPrice(openMakerInputs, perpId);

        (IPerpManager.OpenTakerPositionParams memory openTakerParams, uint256 totalFees) =
            genOpenTakerParams(perpId, openTakerInputs, makerPos);
        mintAndApprove(openTakerInputs.caller, openTakerParams.margin + totalFees);

        vm.prank(openTakerInputs.caller);
        uint256 posId = perpManager.openTakerPos(perpId, openTakerParams);

        IPerpManager.Position memory position = pos(posId);
        bool currentlyLong = position.entryPerpDelta > 0;

        (,,, int256 netMargin,, uint256 notional) = perpManager.quoteClosePosition(posId);
        IMarginRatios.MarginRatios memory mrs = IMarginRatios(marginRatios).marginRatios(config(perpId), false);

        // Current margin ratio should be close to max
        uint256 currentMR = netMargin.toUint256().fullMulDiv(SCALE_1E6, notional);
        vm.assume(currentMR >= mrs.max - 200000 && currentMR <= mrs.max); // Between 180% and 200%
        vm.assume(notional >= 10e6);

        // To push margin ratio above max by reducing exposure:
        // When reducing a long position (selling), we get USD back which increases margin
        // and decrease notional - both effects increase margin ratio.
        // Reduce by 90% of notional to force a very high margin ratio
        int256 reductionAmount = (notional * 9 / 10).toInt256();

        // To decrease exposure:
        // - If long: sell (positive usdDelta)
        // - If short: buy (negative usdDelta)
        int256 targetUsdDelta = currentlyLong ? reductionAmount : -reductionAmount;

        // Ensure within liquidity bounds
        int256 maxDelta = maxTakerNotional(perpId, makerPos, false).toInt256();
        int256 minDelta = -maxTakerNotional(perpId, makerPos, true).toInt256();
        vm.assume(targetUsdDelta >= minDelta && targetUsdDelta <= maxDelta);
        vm.assume(targetUsdDelta.abs() >= 1e6);

        IPerpManager.AdjustNotionalParams memory params = IPerpManager.AdjustNotionalParams({
            posId: posId, usdDelta: targetUsdDelta, perpLimit: targetUsdDelta < 0 ? 0 : type(uint128).max
        });

        vm.expectRevert(IPerpManager.InvalidMarginRatio.selector);
        vm.prank(openTakerInputs.holder);
        perpManager.adjustNotional(params);
    }
}
