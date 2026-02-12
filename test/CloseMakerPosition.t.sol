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

        // Time warp past lockup
        timeWarp = bound(timeWarp, 0, 358 days);
        vm.warp(maker2Pos.makerDetails.unlockTimestamp + timeWarp);

        // Get vault address
        address vault = config(perpId).vault;

        // Capture pre-close state
        CloseTestSnapshot memory before = captureCloseSnapshot(maker2PosId, perpId, openMaker2Inputs.holder, vault);

        // Quote close to get expected values
        (bool quoteSuccess, int256 quotedNetMargin) = this.tryQuoteClose(maker2PosId);
        vm.assume(quoteSuccess);

        (, int256 pnl, int256 funding, int256 expectedNetMargin, bool isLiquidatable, uint256 notional) =
            perpManager.quoteClosePosition(maker2PosId);

        // Close the maker position (skip if no liquidity to receive fees)
        IPerpManager.ClosePositionParams memory closeParams = genCloseMakerPositionParams(maker2PosId);
        vm.prank(openMaker2Inputs.holder);
        try perpManager.closePosition(closeParams) {}
        catch {
            // Skip cases where close fails (e.g., NoLiquidityToReceiveFees)
            return;
        }

        // Capture post-close state
        CloseTestSnapshot memory after_ = captureCloseSnapshot(maker2PosId, perpId, openMaker2Inputs.holder, vault);

        // Check if position still exists (partial close includes zero margin with leftover delta)
        bool positionStillExists = after_.position.margin > 0 || after_.position.entryPerpDelta != 0
            || PoolId.unwrap(after_.position.perpId) != bytes32(0);

        if (!positionStillExists) {
            // Position should be deleted (NFT burned)
            vm.expectRevert(ERC721.TokenDoesNotExist.selector);
            perpManager.ownerOf(maker2PosId);

            // Balance assertions for solvent case
            if (expectedNetMargin > 0 && !isLiquidatable) {
                assertEq(after_.holderBalance, before.holderBalance + uint256(expectedNetMargin));
                assertEq(after_.vaultBalance, before.vaultBalance - uint256(expectedNetMargin));
            }

            // Taker OI should remain unchanged (maker close doesn't affect taker OI)
            assertEq(after_.longOI, before.longOI);
            assertEq(after_.shortOI, before.shortOI);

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
            // Partial close - position converted to taker position
            assertEq(perpManager.ownerOf(maker2PosId), openMaker2Inputs.holder);
            // Maker details should be zeroed (no longer a maker)
            assertEq(after_.position.makerDetails.liquidity, 0);
            assertEq(after_.position.makerDetails.unlockTimestamp, 0);
            // Position has leftover perp exposure or margin
            assertTrue(after_.position.entryPerpDelta != 0 || after_.position.margin > 0);
        }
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
