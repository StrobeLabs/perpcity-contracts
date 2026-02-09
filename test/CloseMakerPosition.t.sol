// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerpManager} from "../src/interfaces/IPerpManager.sol";
import {IMarginRatios} from "../src/interfaces/modules/IMarginRatios.sol";
import {MIN_OPENING_MARGIN} from "../src/libraries/Constants.sol";
import {UniV4Router} from "../src/libraries/UniV4Router.sol";
import {PerpManagerTestBase} from "./base/PerpManagerTestBase.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {ERC721} from "solady/tokens/ERC721.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "solady/utils/SafeCastLib.sol";

contract CloseMakerPositionTest is PerpManagerTestBase {
    using FixedPointMathLib for *;
    using SafeCastLib for *;

    uint32 constant LOCKUP_PERIOD = 7 days;

    function testFuzz_CloseMakerPosition_Reverts_PositionLocked(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);

        openMakerPositionAroundCurrentPrice(openMakerInputs, perpId);
        uint256 posId = 1;

        // Don't warp - position is still locked
        IPerpManager.ClosePositionParams memory closeParams = IPerpManager.ClosePositionParams({
            posId: posId, minAmt0Out: 0, minAmt1Out: 0, maxAmt1In: type(uint128).max
        });

        vm.expectRevert(IPerpManager.PositionLocked.selector);
        vm.prank(openMakerInputs.holder);
        perpManager.closePosition(closeParams);
    }

    function testFuzz_CloseMakerPosition_Reverts_InvalidCaller(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs,
        OpenTakerInputs memory openTakerInputs,
        address caller
    ) public {
        vm.assume(caller != openMakerInputs.holder);
        vm.assume(caller != address(0));

        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);
        IPerpManager.Position memory makerPos = openMakerPositionAroundCurrentPrice(openMakerInputs, perpId);
        uint256 makerPosId = 1;

        // Open taker to filter inputs
        (IPerpManager.OpenTakerPositionParams memory openTakerParams, uint256 totalFees) =
            genOpenTakerParams(perpId, openTakerInputs, makerPos);
        mintAndApprove(openTakerInputs.caller, openTakerParams.margin + totalFees);

        vm.prank(openTakerInputs.caller);
        perpManager.openTakerPos(perpId, openTakerParams);

        // Warp past lockup period
        vm.warp(block.timestamp + LOCKUP_PERIOD + 1);

        // Ensure position is not liquidatable (otherwise non-owner can close it)
        // Use try-catch since quoteClosePosition can overflow with some inputs
        (bool quoteSuccess, int256 netMargin) = this.tryQuoteClose(makerPosId);
        vm.assume(quoteSuccess);

        // Check if liquidatable by checking if netMargin is too low
        // A position is liquidatable when margin ratio < liquidation threshold
        // For simplicity, assume positions with positive net margin are not liquidatable
        vm.assume(netMargin > 0);

        // Get liquidation status directly
        (,,,, bool isLiquidatable,) = perpManager.quoteClosePosition(makerPosId);
        vm.assume(!isLiquidatable);

        IPerpManager.ClosePositionParams memory closeParams = IPerpManager.ClosePositionParams({
            posId: makerPosId, minAmt0Out: 0, minAmt1Out: 0, maxAmt1In: type(uint128).max
        });

        vm.expectRevert(IPerpManager.InvalidCaller.selector);
        vm.prank(caller);
        perpManager.closePosition(closeParams);
    }

    function testFuzz_CloseMakerPosition_Reverts_TokenDoesNotExist(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        uint256 nonExistentPosId
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        createPerp(perpInputs, beacon);

        vm.assume(nonExistentPosId > 0);

        IPerpManager.ClosePositionParams memory closeParams = IPerpManager.ClosePositionParams({
            posId: nonExistentPosId, minAmt0Out: 0, minAmt1Out: 0, maxAmt1In: type(uint128).max
        });

        vm.expectRevert(ERC721.TokenDoesNotExist.selector);
        perpManager.closePosition(closeParams);
    }
}
