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
        OpenMakerInputs memory openMaker1Inputs,
        OpenMakerInputs memory openMaker2Inputs,
        OpenTakerInputs memory openTaker1Inputs,
        OpenTakerInputs memory openTaker2Inputs,
        uint256 timeWarp
    ) public {
        // Setup
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);

        // Open Maker 1 around current price
        IPerpManager.Position memory maker1Pos = openMakerPositionAroundCurrentPrice(openMaker1Inputs, perpId);

        // Open Maker 2 at arbitrary tick range
        (IPerpManager.Position memory maker2Pos, uint256 maker2PosId) = openMakerPosition(openMaker2Inputs, perpId);

        // Open Taker 1
        (IPerpManager.Position memory taker1Pos, uint256 taker1PosId) =
            openTakerPosition(openTaker1Inputs, perpId, maker1Pos);

        // Open Taker 2 (may be opposite direction to create funding imbalance)
        (IPerpManager.Position memory taker2Pos, uint256 taker2PosId) =
            openTakerPosition(openTaker2Inputs, perpId, maker1Pos);

        // Time warp (past maker lockup to ensure liquidity available)
        timeWarp = bound(timeWarp, 7 days, 365 days);
        vm.warp(block.timestamp + timeWarp);

        // Get vault address
        address vault = config(perpId).vault;

        // Capture pre-close state
        CloseTestSnapshot memory before = captureCloseSnapshot(taker2PosId, perpId, openTaker2Inputs.holder, vault);

        // Quote close to get expected values
        (bool quoteSuccess, int256 quotedNetMargin) = this.tryQuoteClose(taker2PosId);
        vm.assume(quoteSuccess);

        (, int256 pnl, int256 funding, int256 expectedNetMargin, bool isLiquidatable, uint256 notional) =
            perpManager.quoteClosePosition(taker2PosId);

        // Close the taker position (skip if no liquidity to receive fees)
        IPerpManager.ClosePositionParams memory closeParams = genCloseTakerPositionParams(taker2PosId);
        vm.prank(openTaker2Inputs.holder);
        try perpManager.closePosition(closeParams) {}
        catch {
            // Skip cases where close fails (e.g., NoLiquidityToReceiveFees)
            return;
        }

        // Capture post-close state
        CloseTestSnapshot memory after_ = captureCloseSnapshot(taker2PosId, perpId, openTaker2Inputs.holder, vault);

        // Check if position still exists (partial close includes zero margin with leftover delta)
        bool positionStillExists = after_.position.margin > 0 || after_.position.entryPerpDelta != 0
            || PoolId.unwrap(after_.position.perpId) != bytes32(0);

        if (!positionStillExists) {
            // Position should be deleted (NFT burned)
            vm.expectRevert(ERC721.TokenDoesNotExist.selector);
            perpManager.ownerOf(taker2PosId);

            // Open interest should decrease by original position size
            uint256 positionSize = before.position.entryPerpDelta.abs();
            if (before.position.entryPerpDelta > 0) assertEq(after_.longOI, before.longOI - positionSize);
            else assertEq(after_.shortOI, before.shortOI - positionSize);

            // Balance assertions for solvent case
            if (expectedNetMargin > 0 && !isLiquidatable) {
                assertEq(after_.holderBalance, before.holderBalance + uint256(expectedNetMargin));
                assertEq(after_.vaultBalance, before.vaultBalance - uint256(expectedNetMargin));
            }

            // Insurance/bad debt assertions for insolvent case
            if (expectedNetMargin <= 0) {
                uint256 badDebt = uint256(-expectedNetMargin);
                if (before.insurance >= badDebt) {
                    assertEq(after_.insurance, before.insurance - uint128(badDebt));
                } else {
                    assertEq(after_.insurance, 0);
                    // ADL triggered - cumlBadDebtX96 increased
                }
            }
        } else {
            // Partial close - position still exists but with different parameters
            assertEq(perpManager.ownerOf(taker2PosId), openTaker2Inputs.holder);
            // The position has leftover exposure or margin
            assertTrue(after_.position.margin > 0 || after_.position.entryPerpDelta != 0);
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
