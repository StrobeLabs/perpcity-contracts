// // SPDX-License-Identifier: GPL-3.0-or-later
// pragma solidity 0.8.30;

// import {Base} from "../Base.sol";
// import "../../src/libraries/Errors.sol";
// import "../../src/libraries/SharedStructs.sol";
// import {IModuleRegistry} from "../../src/interfaces/IModuleRegistry.sol";
// import {Perp} from "../../src/Perp.sol";
// import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
// import {USDC} from "../../src/libraries/Constants.sol";
// import {FlatFees, FlatMarginRatios, WidePriceImpact} from "../utils/PerpTestModules.sol";

// contract LiquidateTakerTest is Base {
//     function test_liquidateTaker_reverts_PositionDoesNotExist_for_uninitialized_position() public {
//         (, Perp perp,) = deployBeaconAndPerp();

//         vm.expectRevert(PositionDoesNotExist.selector);
//         vm.prank(OPEN_MAKER_CALLER);
//         perp.liquidateTaker(1, OPEN_MAKER_CALLER);
//     }

//     function test_liquidateTaker_reverts_NotLiquidatable_when_healthy() public {
//         (, Perp perp,) = deployBeaconAndPerp();
//         openMaker(perp);
//         uint256 posId = openTaker(perp, TAKER_HOLDER, TAKER_HOLDER, TAKER_MARGIN, TAKER_LONG_PERP_DELTA);

//         vm.expectRevert(NotLiquidatable.selector);
//         vm.prank(OPEN_MAKER_CALLER);
//         perp.liquidateTaker(posId, OPEN_MAKER_CALLER);
//     }

//     function test_liquidateTaker_success_closes_liquidatable_position_and_pays_liquidator() public {
//         FlatMarginRatios marginRatios_ = new FlatMarginRatios(1e6, 0.9e6, 0.8e6, 0.1e6, 0.12e6, 0.05e6);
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

//         uint256 liquidatorBalanceBefore = SafeTransferLib.balanceOf(USDC, OPEN_MAKER_CALLER);

//         vm.prank(OPEN_MAKER_CALLER);
//         perp.liquidateTaker(posId, OPEN_MAKER_CALLER);

//         vm.expectRevert();
//         perp.ownerOf(posId);

//         (uint128 longOi, uint128 shortOi) = perp.openInterest();
//         assertEq(longOi, 0);
//         assertEq(shortOi, uint128(uint256((-LARGE_SHORT_PERP_DELTA) - MEDIUM_SHORT_PERP_DELTA)));
//         assertGt(SafeTransferLib.balanceOf(USDC, OPEN_MAKER_CALLER), liquidatorBalanceBefore);
//     }

//     function test_liquidateTaker_success_records_bad_debt_without_socializing_to_open_takers() public {
//         FlatMarginRatios marginRatios_ = new FlatMarginRatios(1e6, 0.9e6, 0.8e6, 0.1e6, 0.12e6, 0.05e6);
//         WidePriceImpact priceImpact_ = new WidePriceImpact();
//         FlatFees fees_ = new FlatFees(0.0001e6, 0.001e6, 0.01e6, 0.01e18, 0.01e18, 2e6);

//         vm.startPrank(owner);
//         moduleRegistry.registerModule(IModuleRegistry.Module.Fees, address(fees_));
//         moduleRegistry.registerModule(IModuleRegistry.Module.MarginRatios, address(marginRatios_));
//         moduleRegistry.registerModule(IModuleRegistry.Module.PriceImpact, address(priceImpact_));
//         vm.stopPrank();

//         (, Perp perp,) = deployBeaconAndPerp(pricing, funding, fees_, marginRatios_, priceImpact_);
//         openMaker(perp, OPEN_MAKER_CALLER, MAKER_HOLDER, 800e6, EXTRA_LIQUIDITY, TICK_LOWER, TICK_UPPER);

//         uint256 victimPosId = openTaker(perp, TAKER_HOLDER, TAKER_HOLDER, 6e6, MEDIUM_LONG_PERP_DELTA);
//         openTaker(perp, makeAddr("survivorTaker"), makeAddr("survivorHolder"), 200e6, TAKER_LONG_PERP_DELTA);
//         openTaker(perp, makeAddr("pressureShort"), makeAddr("pressureShortHolder"), 300e6, LARGE_SHORT_PERP_DELTA);
//         openTaker(perp, makeAddr("pressureShort2"), makeAddr("pressureShortHolder2"), 200e6, MEDIUM_SHORT_PERP_DELTA);

//         uint256 insuranceBefore;
//         (insuranceBefore,,) = perp.feeFund();
//         (uint128 outstandingBefore,) = perp.solvencyState();

//         vm.prank(OPEN_MAKER_CALLER);
//         perp.liquidateTaker(victimPosId, OPEN_MAKER_CALLER);

//         vm.expectRevert();
//         perp.ownerOf(victimPosId);

//         uint256 insuranceAfter;
//         (insuranceAfter,,) = perp.feeFund();
//         (uint128 outstandingAfter,) = perp.solvencyState();

//         assertGt(outstandingAfter, outstandingBefore);
//         assertLt(insuranceAfter, insuranceBefore);
//     }
// }
