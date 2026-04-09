// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../Base.sol";
import {IPerp} from "../../src/interfaces/IPerp.sol";
import {IModuleRegistry} from "../../src/interfaces/IModuleRegistry.sol";
import {Perp} from "../../src/Perp.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {USDC} from "../../src/libraries/Constants.sol";
import {FlatMarginRatios} from "../utils/PerpTestModules.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";

contract BackstopMakerTest is Base {
    address internal immutable BACKSTOP_RECEIVER = makeAddr("backstopReceiver");

    function test_backstopMaker_reverts_PositionDoesNotExist_for_uninitialized_position() public {
        (, Perp perp,) = deployBeaconAndPerp();

        vm.expectRevert(IPerp.PositionDoesNotExist.selector);
        vm.prank(OPEN_TAKER_CALLER);
        perp.backstopMaker(1, BACKSTOP_RECEIVER, 1e6);
    }

    function test_backstopMaker_reverts_NotBackstoppable_when_healthy() public {
        (, Perp perp,) = deployBeaconAndPerp();
        uint256 posId = openMaker(perp);

        vm.expectRevert(IPerp.NotLiquidatable.selector);
        vm.prank(OPEN_TAKER_CALLER);
        perp.backstopMaker(posId, BACKSTOP_RECEIVER, 1e6);
    }

    function test_backstopMaker_success_transfers_position_and_preserves_capacity() public {
        FlatMarginRatios marginRatios_ = new FlatMarginRatios(1e6, 1.01e6, 1.008e6, 0.1e6, 0.05e6, 0.02e6);

        vm.startPrank(owner);
        moduleRegistry.registerModule(IModuleRegistry.Module.MarginRatios, address(marginRatios_));
        vm.stopPrank();

        (, Perp perp,) = deployBeaconAndPerp(pricing, funding, fees, marginRatios_, priceImpact);

        uint256 makerPosId = openMaker(perp, OPEN_MAKER_CALLER, MAKER_HOLDER, 138e6, LIQUIDITY, TICK_LOWER, TICK_UPPER);

        IPerp.Position memory posBefore = position(perp, makerPosId);
        IPerp.MakerDetails memory makerBefore = makerDetails(perp, makerPosId);
        (uint128 longOiBefore, uint128 shortOiBefore) = perp.openInterest();
        (uint128 longCapacityBefore, uint128 shortCapacityBefore) = perp.capacity();
        (,, uint256 marginRatioBefore,,,) = perp.unrealizedMakerValues(makerPosId);
        assertLt(marginRatioBefore, posBefore.backstopMarginRatio);

        uint128 liquidityBefore = StateLibrary.getLiquidity(poolManager, perp.POOL_ID());

        uint128 marginIn = 20e6;
        deal(USDC, OPEN_TAKER_CALLER, marginIn);
        vm.prank(OPEN_TAKER_CALLER);
        SafeTransferLib.safeApprove(USDC, address(perp), marginIn);

        uint256 backstopperBalanceBefore = SafeTransferLib.balanceOf(USDC, OPEN_TAKER_CALLER);

        vm.prank(OPEN_TAKER_CALLER);
        perp.backstopMaker(makerPosId, BACKSTOP_RECEIVER, marginIn);

        IPerp.Position memory posAfter = position(perp, makerPosId);
        IPerp.MakerDetails memory makerAfter = makerDetails(perp, makerPosId);
        (uint128 longOiAfter, uint128 shortOiAfter) = perp.openInterest();
        (uint128 longCapacityAfter, uint128 shortCapacityAfter) = perp.capacity();
        (,, uint256 marginRatioAfter,,,) = perp.unrealizedMakerValues(makerPosId);

        assertEq(perp.ownerOf(makerPosId), BACKSTOP_RECEIVER);
        assertEq(posAfter.delta.amount0(), posBefore.delta.amount0());
        assertEq(posAfter.delta.amount1(), posBefore.delta.amount1());
        assertEq(posAfter.margin, posBefore.margin + int128(marginIn));
        assertEq(makerAfter.liquidity, makerBefore.liquidity);
        assertEq(makerAfter.longSupport, makerBefore.longSupport);
        assertEq(makerAfter.shortSupport, makerBefore.shortSupport);
        assertEq(longOiAfter, longOiBefore);
        assertEq(shortOiAfter, shortOiBefore);
        assertEq(longCapacityAfter, longCapacityBefore);
        assertEq(shortCapacityAfter, shortCapacityBefore);
        assertEq(StateLibrary.getLiquidity(poolManager, perp.POOL_ID()), liquidityBefore);
        assertGe(marginRatioAfter, posAfter.liqMarginRatio);
        assertEq(SafeTransferLib.balanceOf(USDC, OPEN_TAKER_CALLER), backstopperBalanceBefore - marginIn);
    }
}
