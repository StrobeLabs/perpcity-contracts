// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {BaseFuzz} from "../BaseFuzz.sol";
import {Perp} from "src/Perp.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {USDC} from "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import "src/libraries/Structs.sol";

contract LiquidationFuzzTest is BaseFuzz {
    /// forge-config: default.fuzz.runs = 16
    /// forge-config: ci.fuzz.runs = 30000
    function testFuzz_taker_notLiquidatable_at_open(uint128 marginRaw, int256 perpDeltaRaw) public {
        uint128 takerMargin = uint128(_bound(uint256(marginRaw), uint256(MIN_TAKER_MARGIN) * 2, 50e6));
        int256 perpDelta = _boundPerpDelta(perpDeltaRaw, 0.3e6);

        (, Perp perp,) = deployBeaconAndPerp();
        openMaker(perp, OPEN_MAKER_CALLER, MAKER_HOLDER, MAKER_MARGIN, LIQUIDITY, TICK_LOWER, TICK_UPPER);

        deal(USDC, OPEN_TAKER_CALLER, takerMargin);
        vm.startPrank(OPEN_TAKER_CALLER);
        SafeTransferLib.safeApprove(USDC, address(perp), takerMargin);
        uint256 posId;
        try perp.openTaker(
            OpenTakerParams({
                holder: TAKER_HOLDER,
                margin: takerMargin,
                perpDelta: perpDelta,
                amt1Limit: perpDelta > 0 ? MAX_AMT1_IN : 1,
                maxTotalFee: boundUSwapFee(perpDelta),
                deadline: EXPIRE_AFTER
            })
        ) returns (
            uint256 id
        ) {
            posId = id;
        } catch {
            vm.stopPrank();
            return;
        }
        vm.stopPrank();

        address liquidator = makeAddr("liq");
        vm.prank(liquidator);
        vm.expectRevert(Errors.NotLiquidatable.selector);
        perp.liquidateTaker(posId, liquidator, 1);
    }

    /// forge-config: default.fuzz.runs = 8
    /// forge-config: ci.fuzz.runs = 60000
    function testFuzz_liquidate_nonexistentPosition_reverts(uint256 posIdRaw) public {
        uint256 posId = bound(posIdRaw, 1_000, type(uint64).max);

        (, Perp perp,) = deployBeaconAndPerp();
        address liquidator = makeAddr("liq");

        vm.prank(liquidator);
        vm.expectRevert(Errors.PositionDoesNotExist.selector);
        perp.liquidateTaker(posId, liquidator, 1);

        vm.prank(liquidator);
        vm.expectRevert(Errors.PositionDoesNotExist.selector);
        perp.liquidateMaker(posId, liquidator, 1);
    }

    /// forge-config: default.fuzz.runs = 16
    /// forge-config: ci.fuzz.runs = 30000
    function testFuzz_backstop_healthyPositionReverts(uint128 marginRaw, int256 perpDeltaRaw) public {
        uint128 takerMargin = uint128(_bound(uint256(marginRaw), uint256(MIN_TAKER_MARGIN) * 5, 50e6));
        int256 perpDelta = _boundPerpDelta(perpDeltaRaw, 0.2e6);

        (, Perp perp,) = deployBeaconAndPerp();
        openMaker(perp, OPEN_MAKER_CALLER, MAKER_HOLDER, MAKER_MARGIN, LIQUIDITY, TICK_LOWER, TICK_UPPER);

        uint256 posId;
        deal(USDC, OPEN_TAKER_CALLER, takerMargin);
        vm.startPrank(OPEN_TAKER_CALLER);
        SafeTransferLib.safeApprove(USDC, address(perp), takerMargin);
        try perp.openTaker(
            OpenTakerParams({
                holder: TAKER_HOLDER,
                margin: takerMargin,
                perpDelta: perpDelta,
                amt1Limit: perpDelta > 0 ? MAX_AMT1_IN : 1,
                maxTotalFee: boundUSwapFee(perpDelta),
                deadline: EXPIRE_AFTER
            })
        ) returns (
            uint256 id
        ) {
            posId = id;
        } catch {
            vm.stopPrank();
            return;
        }
        vm.stopPrank();

        address backstopper = makeAddr("backstopper");
        deal(USDC, backstopper, 5e6);
        vm.startPrank(backstopper);
        SafeTransferLib.safeApprove(USDC, address(perp), 5e6);
        vm.expectRevert(Errors.NotLiquidatable.selector);
        perp.backstopTaker(posId, 5e6, backstopper, EXPIRE_AFTER);
        vm.stopPrank();
    }
}
