// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerpManager} from "../../src/interfaces/IPerpManager.sol";
import {PerpManagerTestBase} from "./base/PerpManagerTestBase.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {IMarginRatios} from "../../src/interfaces/modules/IMarginRatios.sol";
import {SCALE_1E6} from "../../src/libraries/Constants.sol";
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

        vm.prank(openMakerInputs.holder);
        perpManager.adjustMargin(params);

        //TODO: validate state with asserts
    }

    function testFuzz_AdjustMakerMargin_Reverts_InvalidMarginDelta(DeployBeaconInputs memory beaconInputs, CreatePerpInputs memory perpInputs, OpenMakerInputs memory openMakerInputs, int256 marginDelta) public {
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

    function testFuzz_AdjustMakerMargin_Reverts_InvalidMarginRatio_TooLow(DeployBeaconInputs memory beaconInputs, CreatePerpInputs memory perpInputs, OpenMakerInputs memory openMakerInputs, int256 marginDelta) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);

        IPerpManager.OpenMakerPositionParams memory openMakerParams = genOpenMakerParams(perpId, openMakerInputs);
        mintAndApprove(openMakerInputs.caller, openMakerParams.margin);

        vm.prank(openMakerInputs.caller);
        uint256 posId = perpManager.openMakerPos(perpId, openMakerParams);

        IPerpManager.AdjustMarginParams memory params = genAdjustMarginParams(posId, marginDelta);
        
        (,,,int256 netMargin,, uint256 notional) = perpManager.quoteClosePosition(posId);
        IMarginRatios.MarginRatios memory mrs = IMarginRatios(marginRatios).marginRatios(config(perpId), true);

        uint256 minMargin = notional.fullMulDiv(mrs.min - 1, SCALE_1E6);
        int256 minMarginDelta = minMargin.toInt256() - netMargin;
        params.marginDelta = bound(marginDelta, type(int128).min, minMarginDelta);

        vm.prank(openMakerInputs.holder);
        vm.expectRevert(IPerpManager.InvalidMarginRatio.selector);
        perpManager.adjustMargin(params);
    }

    function testFuzz_AdjustMakerMargin_Reverts_InvalidMarginRatio_TooHigh(DeployBeaconInputs memory beaconInputs, CreatePerpInputs memory perpInputs, OpenMakerInputs memory openMakerInputs, int256 marginDelta) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);

        IPerpManager.OpenMakerPositionParams memory openMakerParams = genOpenMakerParams(perpId, openMakerInputs);
        mintAndApprove(openMakerInputs.caller, openMakerParams.margin);

        vm.prank(openMakerInputs.caller);
        uint256 posId = perpManager.openMakerPos(perpId, openMakerParams);

        IPerpManager.AdjustMarginParams memory params = genAdjustMarginParams(posId, marginDelta);
        
        (,,,int256 netMargin,, uint256 notional) = perpManager.quoteClosePosition(posId);
        IMarginRatios.MarginRatios memory mrs = IMarginRatios(marginRatios).marginRatios(config(perpId), true);

        uint256 maxMargin = notional.fullMulDivUp(mrs.max + 1, SCALE_1E6);
        int256 maxMarginDelta = maxMargin.toInt256() - netMargin;
        params.marginDelta = bound(marginDelta, maxMarginDelta, type(int128).max);

        mintAndApprove(openMakerInputs.holder, uint256(params.marginDelta));

        vm.prank(openMakerInputs.holder);
        vm.expectRevert(IPerpManager.InvalidMarginRatio.selector);
        perpManager.adjustMargin(params);
    }

    function testFuzz_AdjustMakerMargin_Reverts_InvalidMargin() public {
        
    }
}