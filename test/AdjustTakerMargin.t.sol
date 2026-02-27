// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerpManager} from "../../src/interfaces/IPerpManager.sol";
import {IMarginRatios} from "../../src/interfaces/modules/IMarginRatios.sol";
import {MIN_OPENING_MARGIN, SCALE_1E6} from "../../src/libraries/Constants.sol";
import {PerpManagerTestBase} from "./base/PerpManagerTestBase.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {ERC721} from "solady/tokens/ERC721.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "solady/utils/SafeCastLib.sol";

contract AdjustTakerMarginTest is PerpManagerTestBase {
    using FixedPointMathLib for *;
    using SafeCastLib for *;

    function testFuzz_AdjustTakerMargin(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs,
        OpenTakerInputs memory openTakerInputs,
        int256 marginDelta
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

        IPerpManager.AdjustMarginParams memory params = genAdjustMarginParams(posId, marginDelta);
        if (params.marginDelta > 0) mintAndApprove(openTakerInputs.holder, uint256(params.marginDelta));

        IPerpManager.Position memory positionBefore = pos(posId);
        uint256 vaultBalanceBefore = usdc.balanceOf(address(config(perpId).vault));
        uint256 holderBalanceBefore = usdc.balanceOf(openTakerParams.holder);

        vm.prank(openTakerInputs.holder);
        perpManager.adjustMargin(params);

        IPerpManager.Position memory positionAfter = pos(posId);
        assertEq(positionAfter.margin, (positionBefore.margin.toInt256() + params.marginDelta).toUint256());
        assertEq(positionAfter.entryPerpDelta, positionBefore.entryPerpDelta);
        assertEq(positionAfter.entryUsdDelta, positionBefore.entryUsdDelta);
        assertEq(positionAfter.entryCumlFundingX96, positionBefore.entryCumlFundingX96);
        assertEq(positionAfter.entryCumlBadDebtX96, positionBefore.entryCumlBadDebtX96);
        assertEq(positionAfter.entryCumlUtilizationX96, positionBefore.entryCumlUtilizationX96);
        assertEq(positionAfter.marginRatios.min, positionBefore.marginRatios.min);
        assertEq(positionAfter.marginRatios.max, positionBefore.marginRatios.max);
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

        assertEq(
            usdc.balanceOf(address(config(perpId).vault)),
            (vaultBalanceBefore.toInt256() + params.marginDelta).toUint256()
        );
        assertEq(
            usdc.balanceOf(openTakerParams.holder), (holderBalanceBefore.toInt256() - params.marginDelta).toUint256()
        );
    }

    function testFuzz_AdjustTakerMargin_Reverts_TokenDoesNotExist(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs,
        OpenTakerInputs memory openTakerInputs,
        int256 marginDelta,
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

        IPerpManager.AdjustMarginParams memory params = genAdjustMarginParams(posId, marginDelta);
        params.posId = invalidPosId;
        vm.assume(invalidPosId > posId);

        vm.expectRevert(ERC721.TokenDoesNotExist.selector);
        vm.prank(openTakerInputs.holder);
        perpManager.adjustMargin(params);
    }

    function testFuzz_AdjustTakerMargin_Reverts_InvalidCaller(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs,
        OpenTakerInputs memory openTakerInputs,
        int256 marginDelta,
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

        IPerpManager.AdjustMarginParams memory params = genAdjustMarginParams(posId, marginDelta);

        vm.expectRevert(IPerpManager.InvalidCaller.selector);
        vm.prank(caller);
        perpManager.adjustMargin(params);
    }

    function testFuzz_AdjustTakerMargin_Reverts_InvalidMarginDelta(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs,
        OpenTakerInputs memory openTakerInputs,
        int256 marginDelta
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

        IPerpManager.AdjustMarginParams memory params = genAdjustMarginParams(posId, marginDelta);
        params.marginDelta = 0;

        vm.expectRevert(IPerpManager.InvalidMarginDelta.selector);
        vm.prank(openTakerInputs.holder);
        perpManager.adjustMargin(params);
    }

    function testFuzz_AdjustTakerMargin_Reverts_InvalidMarginRatio_TooLow(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs,
        OpenTakerInputs memory openTakerInputs,
        int256 marginDelta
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

        IPerpManager.AdjustMarginParams memory params = genAdjustMarginParams(posId, marginDelta);

        (,,, int256 netMargin,, uint256 notional) = perpManager.quoteClosePosition(posId);
        IMarginRatios.MarginRatios memory mrs = IMarginRatios(marginRatios).marginRatios(config(perpId), false);

        uint256 minMargin = notional.fullMulDiv(mrs.min - 1, SCALE_1E6);
        int256 minMarginDelta = minMargin.toInt256() - netMargin;
        params.marginDelta = bound(marginDelta, type(int128).min, minMarginDelta);
        vm.assume(params.marginDelta != 0);

        vm.prank(openTakerInputs.holder);
        vm.expectRevert(IPerpManager.InvalidMarginRatio.selector);
        perpManager.adjustMargin(params);
    }

    function testFuzz_AdjustTakerMargin_Reverts_InvalidMarginRatio_TooHigh(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs,
        OpenTakerInputs memory openTakerInputs,
        int256 marginDelta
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

        IPerpManager.AdjustMarginParams memory params = genAdjustMarginParams(posId, marginDelta);

        (,,, int256 netMargin,, uint256 notional) = perpManager.quoteClosePosition(posId);
        IMarginRatios.MarginRatios memory mrs = IMarginRatios(marginRatios).marginRatios(config(perpId), false);

        uint256 maxMargin = notional.fullMulDivUp(mrs.max + 1, SCALE_1E6);
        int256 maxMarginDelta = maxMargin.toInt256() - netMargin;
        params.marginDelta = bound(marginDelta, maxMarginDelta, type(int128).max);
        vm.assume(params.marginDelta != 0);

        mintAndApprove(openTakerInputs.holder, uint256(params.marginDelta));

        vm.prank(openTakerInputs.holder);
        vm.expectRevert(IPerpManager.InvalidMarginRatio.selector);
        perpManager.adjustMargin(params);
    }

    function testFuzz_AdjustTakerMargin_Reverts_InvalidMargin(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs,
        OpenTakerInputs memory openTakerInputs,
        int256 marginDelta
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);
        IPerpManager.Position memory makerPos = openMakerPositionAroundCurrentPrice(openMakerInputs, perpId);

        openTakerInputs.notional = 0; // to ensure inputs.notional is bounded to minNotional (margin will be ~= MIN_OPENING_MARGIN)
        (IPerpManager.OpenTakerPositionParams memory openTakerParams, uint256 totalFees) =
            genOpenTakerParams(perpId, openTakerInputs, makerPos);
        mintAndApprove(openTakerInputs.caller, openTakerParams.margin + totalFees);

        vm.prank(openTakerInputs.caller);
        uint256 posId = perpManager.openTakerPos(perpId, openTakerParams);

        IPerpManager.AdjustMarginParams memory params = genAdjustMarginParams(posId, marginDelta);
        params.marginDelta = MIN_OPENING_MARGIN.toInt256() - pos(posId).margin.toInt256() - 1;

        (,,, int256 netMargin,, uint256 notional) = perpManager.quoteClosePosition(posId);
        uint256 mr = (netMargin + params.marginDelta).toUint256().fullMulDiv(SCALE_1E6, notional);
        IMarginRatios.MarginRatios memory mrs = IMarginRatios(marginRatios).marginRatios(config(perpId), false);
        vm.assume(mr >= mrs.min && mr <= mrs.max);

        vm.prank(openTakerInputs.holder);
        vm.expectRevert(IPerpManager.InvalidMargin.selector);
        perpManager.adjustMargin(params);
    }
}
