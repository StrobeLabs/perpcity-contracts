// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {PerpManagerTestBase} from "./base/PerpManagerTestBase.sol";
import {IPerpManager} from "../../src/interfaces/IPerpManager.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {console2} from "forge-std/console2.sol";
import {SafeCastLib} from "solady/utils/SafeCastLib.sol";

contract AdjustNotionalTest is PerpManagerTestBase {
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

        (bytes memory unexpectedReason,
            int256 pnl,
            int256 funding,
            int256 netMargin,
            bool wasLiquidated,
            uint256 notional) = perpManager.quoteClosePosition(posId);

        console2.log("before adjustNotional netMargin: %6e", netMargin);
        console2.log("before adjustNotional notional: %6e", notional);
        console2.log("before adjustNotional margin ratio: %6e", SafeCastLib.toUint256(netMargin) * 1e6 / notional);

        (IPerpManager.AdjustNotionalParams memory params,) = genAdjustNotionalParams(posId, usdDelta, makerPos, deltaGroup);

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

        (IPerpManager.AdjustNotionalParams memory params,) = genAdjustNotionalParams(posId, usdDelta, makerPos, deltaGroup);

        vm.expectRevert(IPerpManager.InvalidCaller.selector);
        vm.prank(caller);
        perpManager.adjustNotional(params);
    }

    function testFuzz_AdjustNotional_Reverts_MakerNotAllowed(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs,
        OpenTakerInputs memory openTakerInputs,
        int256 usdDelta,
        bool deltaGroup,
        address caller
    ) public {

    }

    function testFuzz_AdjustNotional_Reverts_ZeroDelta_UsdDelta(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs,
        OpenTakerInputs memory openTakerInputs,
        int256 usdDelta,
        bool deltaGroup,
        address caller
    ) public {

    }

    function testFuzz_AdjustNotional_Reverts_ZeroDelta_SmallSwapAmount(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs,
        OpenTakerInputs memory openTakerInputs,
        int256 usdDelta,
        bool deltaGroup,
        address caller
    ) public {

    }

    function testFuzz_AdjustNotional_Reverts_CouldNotFullyFill(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs,
        OpenTakerInputs memory openTakerInputs,
        int256 usdDelta,
        bool deltaGroup,
        address caller
    ) public {

    }

    function testFuzz_AdjustNotional_Reverts_InvalidMarginRatio_TooLow(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs,
        OpenTakerInputs memory openTakerInputs,
        int256 usdDelta,
        bool deltaGroup,
        address caller
    ) public {

    }

    function testFuzz_AdjustNotional_Reverts_InvalidMarginRatio_TooHigh(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs,
        OpenTakerInputs memory openTakerInputs,
        int256 usdDelta,
        bool deltaGroup,
        address caller
    ) public {

    }
}
