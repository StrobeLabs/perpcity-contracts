// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerpManager} from "../src/interfaces/IPerpManager.sol";
import {IMarginRatios} from "../src/interfaces/modules/IMarginRatios.sol";
import "../src/libraries/Constants.sol";
import {UniV4Router} from "../src/libraries/UniV4Router.sol";
import {PerpManagerTestBase} from "./base/PerpManagerTestBase.sol";
import {ITwAvg} from "@strobe/beacons/src/interfaces/ITwAvg.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {ERC721} from "solady/tokens/ERC721.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "solady/utils/SafeCastLib.sol";

contract CloseTakerPositionTest is PerpManagerTestBase {
    using FixedPointMathLib for *;
    using SafeCastLib for *;

    function testFuzz_CloseTakerPosition(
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

        IPerpManager.Position memory positionBefore = pos(posId);
        (uint128 longOIBefore, uint128 shortOIBefore) = perpManager.takerOpenInterest(perpId);
        uint256 holderBalanceBefore = usdc.balanceOf(openTakerInputs.holder);
        address vault = config(perpId).vault;
        uint256 vaultBalanceBefore = usdc.balanceOf(vault);

        IPerpManager.ClosePositionParams memory params = genCloseTakerPositionParams(posId);

        vm.prank(openTakerInputs.holder);
        perpManager.closePosition(params);

        // Check if position still exists (partial close case)
        IPerpManager.Position memory positionAfter = pos(posId);
        bool wasPartialClose = positionAfter.margin > 0;

        if (!wasPartialClose) {
            // Position should be deleted (NFT burned)
            vm.expectRevert(ERC721.TokenDoesNotExist.selector);
            perpManager.ownerOf(posId);

            // Open interest should decrease by original position size
            (uint128 longOIAfter, uint128 shortOIAfter) = perpManager.takerOpenInterest(perpId);
            uint256 positionSize = positionBefore.entryPerpDelta.abs();
            if (positionBefore.entryPerpDelta > 0) assertEq(longOIAfter, longOIBefore - positionSize);
            else assertEq(shortOIAfter, shortOIBefore - positionSize);
        } else {
            // Partial close - position still exists but with different parameters
            assertEq(perpManager.ownerOf(posId), openTakerInputs.holder);
            // The position was converted to a taker position with leftover exposure
            assertTrue(positionAfter.margin > 0);
        }
    }

    function testFuzz_CloseTakerPosition_Reverts_InvalidCaller(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs,
        OpenTakerInputs memory openTakerInputs,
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

        IPerpManager.ClosePositionParams memory params = genCloseTakerPositionParams(posId);

        vm.expectRevert(IPerpManager.InvalidCaller.selector);
        vm.prank(caller);
        perpManager.closePosition(params);
    }

    function testFuzz_CloseTakerPosition_Reverts_TokenDoesNotExist(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs,
        uint256 nonExistentPosId
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);
        openMakerPositionAroundCurrentPrice(openMakerInputs, perpId);

        vm.assume(nonExistentPosId > 1);

        IPerpManager.ClosePositionParams memory params = IPerpManager.ClosePositionParams({
            posId: nonExistentPosId, minAmt0Out: 0, minAmt1Out: 0, maxAmt1In: type(uint128).max
        });

        vm.expectRevert(ERC721.TokenDoesNotExist.selector);
        perpManager.closePosition(params);
    }

    function testFuzz_CloseTakerPosition_Reverts_MinimumAmountInsufficient(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs,
        OpenTakerInputs memory openTakerInputs
    ) public {
        openTakerInputs.isLong = true;

        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);
        IPerpManager.Position memory makerPos = openMakerPositionAroundCurrentPrice(openMakerInputs, perpId);

        (IPerpManager.OpenTakerPositionParams memory openTakerParams, uint256 totalFees) =
            genOpenTakerParams(perpId, openTakerInputs, makerPos);
        mintAndApprove(openTakerInputs.caller, openTakerParams.margin + totalFees);

        vm.prank(openTakerInputs.caller);
        uint256 posId = perpManager.openTakerPos(perpId, openTakerParams);

        IPerpManager.ClosePositionParams memory params = IPerpManager.ClosePositionParams({
            posId: posId, minAmt0Out: 0, minAmt1Out: type(uint128).max, maxAmt1In: type(uint128).max
        });

        vm.expectRevert(UniV4Router.MinimumAmountInsufficient.selector);
        vm.prank(openTakerInputs.holder);
        perpManager.closePosition(params);
    }

    function testFuzz_CloseTakerPosition_Reverts_MaximumAmountExceeded(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs,
        OpenTakerInputs memory openTakerInputs
    ) public {
        openTakerInputs.isLong = false;

        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);
        IPerpManager.Position memory makerPos = openMakerPositionAroundCurrentPrice(openMakerInputs, perpId);

        (IPerpManager.OpenTakerPositionParams memory openTakerParams, uint256 totalFees) =
            genOpenTakerParams(perpId, openTakerInputs, makerPos);
        mintAndApprove(openTakerInputs.caller, openTakerParams.margin + totalFees);

        vm.prank(openTakerInputs.caller);
        uint256 posId = perpManager.openTakerPos(perpId, openTakerParams);

        IPerpManager.ClosePositionParams memory params =
            IPerpManager.ClosePositionParams({posId: posId, minAmt0Out: 0, minAmt1Out: 0, maxAmt1In: 0});

        vm.expectRevert(UniV4Router.MaximumAmountExceeded.selector);
        vm.prank(openTakerInputs.holder);
        perpManager.closePosition(params);
    }
}
