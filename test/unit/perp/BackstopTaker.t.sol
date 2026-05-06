// // SPDX-License-Identifier: GPL-3.0-or-later
// pragma solidity 0.8.30;

// import {Base} from "../Base.sol";
// import "../../src/libraries/Errors.sol";
// import "../../src/libraries/SharedStructs.sol";
// import {IModuleRegistry} from "../../src/interfaces/IModuleRegistry.sol";
// import {Perp} from "../../src/Perp.sol";
// import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
// import {USDC} from "../../src/libraries/Constants.sol";
// import {FlatMarginRatios, WidePriceImpact} from "../utils/PerpTestModules.sol";

// contract BackstopTakerTest is Base {
//     address internal immutable BACKSTOP_RECEIVER = makeAddr("backstopReceiver");

//     function test_backstopTaker_reverts_PositionDoesNotExist_for_uninitialized_position() public {
//         (, Perp perp,) = deployBeaconAndPerp();

//         vm.expectRevert(PositionDoesNotExist.selector);
//         vm.prank(OPEN_MAKER_CALLER);
//         perp.backstopTaker(1, 1e6, BACKSTOP_RECEIVER);
//     }

//     function test_backstopTaker_reverts_NotBackstoppable_when_healthy() public {
//         (, Perp perp,) = deployBeaconAndPerp();
//         openMaker(perp);
//         uint256 posId = openTaker(perp, TAKER_HOLDER, TAKER_HOLDER, TAKER_MARGIN, TAKER_LONG_PERP_DELTA);

//         vm.expectRevert(NotLiquidatable.selector);
//         vm.prank(OPEN_MAKER_CALLER);
//         perp.backstopTaker(posId, 1e6, BACKSTOP_RECEIVER);
//     }

//     function test_backstopTaker_reverts_MarginRatioTooLow_when_margin_in_is_insufficient() public {
//         FlatMarginRatios marginRatios_ = new FlatMarginRatios(1e6, 0.9e6, 0.8e6, 0.1e6, 0.12e6, 0.115e6);
//         WidePriceImpact priceImpact_ = new WidePriceImpact();

//         vm.startPrank(owner);
//         moduleRegistry.registerModule(IModuleRegistry.Module.MarginRatios, address(marginRatios_));
//         moduleRegistry.registerModule(IModuleRegistry.Module.PriceImpact, address(priceImpact_));
//         vm.stopPrank();

//         (, Perp perp,) = deployBeaconAndPerp(pricing, funding, fees, marginRatios_, priceImpact_);
//         openMaker(perp, OPEN_MAKER_CALLER, MAKER_HOLDER, 800e6, EXTRA_LIQUIDITY, TICK_LOWER, TICK_UPPER);

//         uint256 posId = openTaker(perp, TAKER_HOLDER, TAKER_HOLDER, 6e6, MEDIUM_LONG_PERP_DELTA);
//         openTaker(perp, makeAddr("pressureShort"), makeAddr("pressureShortHolder"), 300e6, LARGE_SHORT_PERP_DELTA);
//         openTaker(perp, makeAddr("pressureShort2"), makeAddr("pressureShortHolder2"), 200e6, MEDIUM_SHORT_PERP_DELTA);

//         deal(USDC, OPEN_MAKER_CALLER, 1);
//         vm.prank(OPEN_MAKER_CALLER);
//         SafeTransferLib.safeApprove(USDC, address(perp), 1);

//         vm.expectRevert(MarginRatioTooLow.selector);
//         vm.prank(OPEN_MAKER_CALLER);
//         perp.backstopTaker(posId, 1, BACKSTOP_RECEIVER);
//     }

//     function test_backstopTaker_success_transfers_position_and_preserves_open_interest() public {
//         FlatMarginRatios marginRatios_ = new FlatMarginRatios(1e6, 0.9e6, 0.8e6, 0.1e6, 0.12e6, 0.115e6);
//         WidePriceImpact priceImpact_ = new WidePriceImpact();

//         vm.startPrank(owner);
//         moduleRegistry.registerModule(IModuleRegistry.Module.MarginRatios, address(marginRatios_));
//         moduleRegistry.registerModule(IModuleRegistry.Module.PriceImpact, address(priceImpact_));
//         vm.stopPrank();

//         (, Perp perp,) = deployBeaconAndPerp(pricing, funding, fees, marginRatios_, priceImpact_);
//         openMaker(perp, OPEN_MAKER_CALLER, MAKER_HOLDER, 800e6, EXTRA_LIQUIDITY, TICK_LOWER, TICK_UPPER);

//         uint256 posId = openTaker(perp, TAKER_HOLDER, TAKER_HOLDER, 6e6, MEDIUM_LONG_PERP_DELTA);
//         openTaker(perp, makeAddr("pressureShort"), makeAddr("pressureShortHolder"), 300e6, LARGE_SHORT_PERP_DELTA);
//         openTaker(perp, makeAddr("pressureShort2"), makeAddr("pressureShortHolder2"), 200e6, MEDIUM_SHORT_PERP_DELTA);

//         Position memory posBefore = position(perp, posId);
//         (uint128 longOiBefore, uint128 shortOiBefore) = perp.openInterest();

//         uint128 marginIn = 20e6;
//         deal(USDC, OPEN_MAKER_CALLER, marginIn);
//         vm.prank(OPEN_MAKER_CALLER);
//         SafeTransferLib.safeApprove(USDC, address(perp), marginIn);

//         uint256 backstopperBalanceBefore = SafeTransferLib.balanceOf(USDC, OPEN_MAKER_CALLER);

//         vm.prank(OPEN_MAKER_CALLER);
//         perp.backstopTaker(posId, marginIn, BACKSTOP_RECEIVER);

//         Position memory posAfter = position(perp, posId);
//         (uint128 longOiAfter, uint128 shortOiAfter) = perp.openInterest();

//         assertEq(perp.ownerOf(posId), BACKSTOP_RECEIVER);
//         assertEq(posAfter.delta.amount0(), posBefore.delta.amount0());
//         assertEq(posAfter.delta.amount1(), posBefore.delta.amount1());
//         assertEq(posAfter.margin, posBefore.margin + marginIn);
//         assertEq(longOiAfter, longOiBefore);
//         assertEq(shortOiAfter, shortOiBefore);
//         assertEq(SafeTransferLib.balanceOf(USDC, OPEN_MAKER_CALLER), backstopperBalanceBefore - marginIn);
//     }
// }
