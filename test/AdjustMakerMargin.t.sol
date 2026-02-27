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

contract AdjustMakerMarginTest is PerpManagerTestBase {
    using FixedPointMathLib for *;
    using SafeCastLib for *;

    function testFuzz_AdjustMakerMargin(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs,
        int256 marginDelta
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);

        IPerpManager.OpenMakerPositionParams memory openMakerParams = genOpenMakerParams(perpId, openMakerInputs);
        mintAndApprove(openMakerInputs.caller, openMakerParams.margin);

        vm.prank(openMakerInputs.caller);
        uint256 posId = perpManager.openMakerPos(perpId, openMakerParams);

        IPerpManager.AdjustMarginParams memory params = genAdjustMarginParams(posId, marginDelta);
        if (params.marginDelta > 0) mintAndApprove(openMakerInputs.holder, uint256(params.marginDelta));

        IPerpManager.Position memory positionBefore = pos(posId);
        uint256 vaultBalanceBefore = usdc.balanceOf(address(config(perpId).vault));
        uint256 holderBalanceBefore = usdc.balanceOf(openMakerParams.holder);

        vm.prank(openMakerInputs.holder);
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
            usdc.balanceOf(openMakerParams.holder), (holderBalanceBefore.toInt256() - params.marginDelta).toUint256()
        );
    }

    function testFuzz_AdjustMakerMargin_Reverts_TokenDoesNotExist(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs,
        int256 marginDelta,
        uint256 invalidPosId
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);

        IPerpManager.OpenMakerPositionParams memory openMakerParams = genOpenMakerParams(perpId, openMakerInputs);
        mintAndApprove(openMakerInputs.caller, openMakerParams.margin);

        vm.prank(openMakerInputs.caller);
        uint256 posId = perpManager.openMakerPos(perpId, openMakerParams);

        IPerpManager.AdjustMarginParams memory params = genAdjustMarginParams(posId, marginDelta);
        params.posId = invalidPosId;
        vm.assume(invalidPosId > posId);

        vm.prank(openMakerInputs.holder);
        vm.expectRevert(ERC721.TokenDoesNotExist.selector);
        perpManager.adjustMargin(params);
    }

    function testFuzz_AdjustMakerMargin_Reverts_InvalidCaller(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs,
        int256 marginDelta,
        address caller
    ) public {
        vm.assume(caller != openMakerInputs.holder);
        vm.assume(caller != address(0));

        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);

        IPerpManager.OpenMakerPositionParams memory openMakerParams = genOpenMakerParams(perpId, openMakerInputs);
        mintAndApprove(openMakerInputs.caller, openMakerParams.margin);

        vm.prank(openMakerInputs.caller);
        uint256 posId = perpManager.openMakerPos(perpId, openMakerParams);

        IPerpManager.AdjustMarginParams memory params = genAdjustMarginParams(posId, marginDelta);

        vm.prank(caller);
        vm.expectRevert(IPerpManager.InvalidCaller.selector);
        perpManager.adjustMargin(params);
    }

    function testFuzz_AdjustMakerMargin_Reverts_InvalidMarginDelta(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs,
        int256 marginDelta
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);

        IPerpManager.OpenMakerPositionParams memory openMakerParams = genOpenMakerParams(perpId, openMakerInputs);
        mintAndApprove(openMakerInputs.caller, openMakerParams.margin);

        vm.prank(openMakerInputs.caller);
        uint256 posId = perpManager.openMakerPos(perpId, openMakerParams);

        IPerpManager.AdjustMarginParams memory params = genAdjustMarginParams(posId, marginDelta);
        params.marginDelta = 0;

        vm.prank(openMakerInputs.holder);
        vm.expectRevert(IPerpManager.InvalidMarginDelta.selector);
        perpManager.adjustMargin(params);
    }

    function testFuzz_AdjustMakerMargin_Reverts_InvalidMarginRatio_TooLow(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs,
        int256 marginDelta
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);

        IPerpManager.OpenMakerPositionParams memory openMakerParams = genOpenMakerParams(perpId, openMakerInputs);
        mintAndApprove(openMakerInputs.caller, openMakerParams.margin);

        vm.prank(openMakerInputs.caller);
        uint256 posId = perpManager.openMakerPos(perpId, openMakerParams);

        IPerpManager.AdjustMarginParams memory params = genAdjustMarginParams(posId, marginDelta);

        (,,, int256 netMargin,, uint256 notional) = perpManager.quoteClosePosition(posId);
        IMarginRatios.MarginRatios memory mrs = IMarginRatios(marginRatios).marginRatios(config(perpId), true);

        uint256 minMargin = notional.fullMulDiv(mrs.min - 1, SCALE_1E6);
        int256 minMarginDelta = minMargin.toInt256() - netMargin;
        params.marginDelta = bound(marginDelta, type(int128).min, minMarginDelta);

        vm.prank(openMakerInputs.holder);
        vm.expectRevert(IPerpManager.InvalidMarginRatio.selector);
        perpManager.adjustMargin(params);
    }

    function testFuzz_AdjustMakerMargin_Reverts_InvalidMarginRatio_TooHigh(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs,
        int256 marginDelta
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);

        IPerpManager.OpenMakerPositionParams memory openMakerParams = genOpenMakerParams(perpId, openMakerInputs);
        mintAndApprove(openMakerInputs.caller, openMakerParams.margin);

        vm.prank(openMakerInputs.caller);
        uint256 posId = perpManager.openMakerPos(perpId, openMakerParams);

        IPerpManager.AdjustMarginParams memory params = genAdjustMarginParams(posId, marginDelta);

        (,,, int256 netMargin,, uint256 notional) = perpManager.quoteClosePosition(posId);
        IMarginRatios.MarginRatios memory mrs = IMarginRatios(marginRatios).marginRatios(config(perpId), true);

        uint256 maxMargin = notional.fullMulDivUp(mrs.max + 1, SCALE_1E6);
        int256 maxMarginDelta = maxMargin.toInt256() - netMargin;
        params.marginDelta = bound(marginDelta, maxMarginDelta, type(int128).max);
        vm.assume(params.marginDelta != 0);

        mintAndApprove(openMakerInputs.holder, uint256(params.marginDelta));

        vm.prank(openMakerInputs.holder);
        vm.expectRevert(IPerpManager.InvalidMarginRatio.selector);
        perpManager.adjustMargin(params);
    }

    function testFuzz_AdjustMakerMargin_Reverts_InvalidMargin(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs,
        int256 marginDelta
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);

        openMakerInputs.margin = MIN_OPENING_MARGIN;
        IPerpManager.OpenMakerPositionParams memory openMakerParams = genOpenMakerParams(perpId, openMakerInputs);
        mintAndApprove(openMakerInputs.caller, openMakerParams.margin);

        vm.prank(openMakerInputs.caller);
        uint256 posId = perpManager.openMakerPos(perpId, openMakerParams);

        IPerpManager.AdjustMarginParams memory params = genAdjustMarginParams(posId, marginDelta);
        params.marginDelta = MIN_OPENING_MARGIN.toInt256() - pos(posId).margin.toInt256() - 1;

        (,,, int256 netMargin,, uint256 notional) = perpManager.quoteClosePosition(posId);
        uint256 mr = (netMargin + params.marginDelta).toUint256().fullMulDiv(SCALE_1E6, notional);
        IMarginRatios.MarginRatios memory mrs = IMarginRatios(marginRatios).marginRatios(config(perpId), true);
        vm.assume(mr >= mrs.min && mr <= mrs.max);

        vm.prank(openMakerInputs.holder);
        vm.expectRevert(IPerpManager.InvalidMargin.selector);
        perpManager.adjustMargin(params);
    }
}
