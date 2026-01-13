// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerpManager} from "../../src/interfaces/IPerpManager.sol";
import {PerpManagerTestBase} from "./base/PerpManagerTestBase.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";

contract AdjustMakerMarginTest is PerpManagerTestBase {
    function testFuzz_AdjustMakerMargin(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs,
        int256 marginDelta
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);

        IPerpManager.OpenMakerPositionParams memory params = genOpenMakerParams(perpId, openMakerInputs);
        mintAndApprove(openMakerInputs.caller, params.margin);

        vm.prank(openMakerInputs.caller);
        uint256 posId = perpManager.openMakerPos(perpId, params);

        IPerpManager.AdjustMarginParams memory adjustMarginParams = genAdjustMarginParams(posId, marginDelta);

        vm.prank(openMakerInputs.caller);
        perpManager.adjustMargin(adjustMarginParams);
    }
}