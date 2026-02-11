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

contract CloseMakerPositionTest is PerpManagerTestBase {
    using FixedPointMathLib for *;
    using SafeCastLib for *;

    uint32 constant LOCKUP_PERIOD = 7 days;

    function testFuzz_CloseMakerPosition(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs,
        OpenTakerInputs memory openTakerInputs
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);

        IPerpManager.Position memory makerPos = openMakerPositionAroundCurrentPrice(openMakerInputs, perpId);
        uint256 makerPosId = 1;

        vm.warp(makerPos.makerDetails.unlockTimestamp);

        // Capture state before close
        // IPerpManager.Position memory positionBefore = pos(makerPosId);
        // (uint128 longOIBefore, uint128 shortOIBefore) = perpManager.takerOpenInterest(perpId);
        // uint256 holderBalanceBefore = usdc.balanceOf(openMakerInputs.holder);
        // address vault = config(perpId).vault;
        // uint256 vaultBalanceBefore = usdc.balanceOf(vault);
        // uint128 insuranceBefore = perpManager.insurance(perpId);
        // int256 fundingPerSecondBefore = perpManager.fundingPerSecondX96(perpId);

        // Quote close to get expected values
        // (bool quoteSuccess, int256 netMargin) = this.tryQuoteClose(makerPosId);
        // vm.assume(quoteSuccess);
        // vm.assume(netMargin > 0); // Ensure position is solvent

        // (, int256 pnl, int256 funding, int256 expectedNetMargin, bool isLiquidatable, uint256 notional) =
        //     perpManager.quoteClosePosition(makerPosId);
        // vm.assume(!isLiquidatable);

        // Close the maker position
        IPerpManager.ClosePositionParams memory closeParams = genCloseMakerPositionParams(makerPosId);

        vm.prank(openMakerInputs.holder);
        perpManager.closePosition(closeParams);

        // // Check if position still exists (partial close case - maker becomes taker)
        // IPerpManager.Position memory positionAfter = pos(makerPosId);
        // bool wasPartialClose = positionAfter.margin > 0;

        // if (!wasPartialClose) {
        //     // Position should be deleted (NFT burned)
        //     vm.expectRevert(ERC721.TokenDoesNotExist.selector);
        //     perpManager.ownerOf(makerPosId);

        //     // Holder should receive net margin
        //     uint256 holderBalanceAfter = usdc.balanceOf(openMakerInputs.holder);
        //     assertEq(holderBalanceAfter, holderBalanceBefore + uint256(expectedNetMargin));

        //     // Vault balance should decrease by net margin
        //     uint256 vaultBalanceAfter = usdc.balanceOf(vault);
        //     assertEq(vaultBalanceAfter, vaultBalanceBefore - uint256(expectedNetMargin));

        //     // Taker OI should remain unchanged (maker close doesn't affect taker OI)
        //     (uint128 longOIAfter, uint128 shortOIAfter) = perpManager.takerOpenInterest(perpId);
        //     assertEq(longOIAfter, longOIBefore);
        //     assertEq(shortOIAfter, shortOIBefore);
        // } else {
        //     // Partial close - position converted to taker position
        //     assertEq(perpManager.ownerOf(makerPosId), openMakerInputs.holder);
        //     // Maker details should be zeroed (no longer a maker)
        //     assertEq(positionAfter.makerDetails.liquidity, 0);
        //     assertEq(positionAfter.makerDetails.unlockTimestamp, 0);
        //     // Position has leftover perp exposure
        //     assertTrue(positionAfter.entryPerpDelta != 0);
        // }

        // // Funding per second should be updated
        // int256 fundingPerSecondAfter = perpManager.fundingPerSecondX96(perpId);
        // // Funding rate may change based on OI changes
        // assertTrue(fundingPerSecondAfter != 0 || fundingPerSecondBefore != 0 || true); // Always true, just checking it doesn't revert
    }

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
        address caller
    ) public {
        vm.assume(caller != openMakerInputs.holder);
        vm.assume(caller != address(0));

        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);

        IPerpManager.Position memory makerPos = openMakerPositionAroundCurrentPrice(openMakerInputs, perpId);
        uint256 makerPosId = 1;

        vm.warp(makerPos.makerDetails.unlockTimestamp);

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

        IPerpManager.ClosePositionParams memory closeParams = IPerpManager.ClosePositionParams({
            posId: nonExistentPosId, minAmt0Out: 0, minAmt1Out: 0, maxAmt1In: type(uint128).max
        });

        vm.expectRevert(ERC721.TokenDoesNotExist.selector);
        perpManager.closePosition(closeParams);
    }

    function testFuzz_CloseMakerPosition_Reverts_MinimumAmountInsufficient(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        OpenMakerInputs memory openMakerInputs
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);

        IPerpManager.Position memory makerPos = openMakerPositionAroundCurrentPrice(openMakerInputs, perpId);
        uint256 makerPosId = 1;

        vm.warp(makerPos.makerDetails.unlockTimestamp);

        uint128 impossibleMinAmt = type(uint128).max;
        uint128 impossibleMaxAmt = 0;

        IPerpManager.ClosePositionParams memory closeParams = IPerpManager.ClosePositionParams({
            posId: makerPosId, minAmt0Out: impossibleMinAmt, minAmt1Out: impossibleMinAmt, maxAmt1In: impossibleMaxAmt
        });

        vm.expectRevert(UniV4Router.MinimumAmountInsufficient.selector);
        vm.prank(openMakerInputs.holder);
        perpManager.closePosition(closeParams);
    }
}
