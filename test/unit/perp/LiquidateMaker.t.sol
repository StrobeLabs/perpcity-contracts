// // SPDX-License-Identifier: GPL-3.0-or-later
// pragma solidity 0.8.30;

// import {Base} from "../Base.sol";
// import "../../src/libraries/Errors.sol";
// import "../../src/libraries/SharedStructs.sol";
// import {IModuleRegistry} from "../../src/interfaces/IModuleRegistry.sol";
// import {Perp} from "../../src/Perp.sol";
// import {USDC} from "../../src/libraries/Constants.sol";
// import {FlatFees, FlatMarginRatios, WidePriceImpact} from "../utils/PerpTestModules.sol";

// contract LiquidateMakerTest is Base {
//     function test_liquidateMaker_reverts_PositionDoesNotExist_for_uninitialized_position() public {
//         (, Perp perp,) = deployBeaconAndPerp();

//         vm.expectRevert(PositionDoesNotExist.selector);
//         vm.prank(OPEN_TAKER_CALLER);
//         perp.liquidateMaker(1, OPEN_TAKER_CALLER);
//     }

//     function test_liquidateMaker_reverts_NotLiquidatable_when_healthy() public {
//         (, Perp perp,) = deployBeaconAndPerp();
//         uint256 posId = openMaker(perp);

//         vm.expectRevert(NotLiquidatable.selector);
//         vm.prank(OPEN_TAKER_CALLER);
//         perp.liquidateMaker(posId, OPEN_TAKER_CALLER);
//     }

//     function test_liquidateMaker_success_records_bad_debt_without_socializing_to_open_takers() public {
//         FlatMarginRatios marginRatios_ = new FlatMarginRatios(1e6, 1e6, 0.9e6, 0.1e6, 0.05e6, 0.02e6);
//         WidePriceImpact priceImpact_ = new WidePriceImpact();
//         FlatFees fees_ = new FlatFees(0.0001e6, 0.001e6, 0.01e6, 0.01e18, 0.01e18, 2e6);

//         vm.startPrank(owner);
//         moduleRegistry.registerModule(IModuleRegistry.Module.Fees, address(fees_));
//         moduleRegistry.registerModule(IModuleRegistry.Module.MarginRatios, address(marginRatios_));
//         moduleRegistry.registerModule(IModuleRegistry.Module.PriceImpact, address(priceImpact_));
//         vm.stopPrank();

//         (, Perp perp,) = deployBeaconAndPerp(pricing, funding, fees_, marginRatios_, priceImpact_);

//         uint256 makerPosId = openMaker(perp, OPEN_MAKER_CALLER, MAKER_HOLDER, 140e6, LIQUIDITY, TICK_LOWER, TICK_UPPER);
//         openMaker(
//             perp, makeAddr("deepMaker"), makeAddr("deepMakerHolder"), 800e6, EXTRA_LIQUIDITY, TICK_LOWER, TICK_UPPER
//         );
//         uint256 survivorTakerPosId =
//             openTaker(perp, makeAddr("survivorTaker"), makeAddr("survivorHolder"), 200e6, TAKER_LONG_PERP_DELTA);
//         openTaker(perp, OPEN_TAKER_CALLER, OPEN_TAKER_CALLER, 150e6, MEDIUM_LONG_PERP_DELTA);
//         openTaker(perp, makeAddr("pressureLong2"), makeAddr("pressureLongHolder2"), 100e6, TAKER_LONG_PERP_DELTA);

//         uint256 insuranceBefore;
//         (insuranceBefore,,) = perp.feeFund();
//         (uint128 outstandingBefore,) = perp.solvencyState();

//         vm.prank(OPEN_TAKER_CALLER);
//         perp.liquidateMaker(makerPosId, OPEN_TAKER_CALLER);

//         uint256 insuranceAfter;
//         (insuranceAfter,,) = perp.feeFund();
//         (uint128 outstandingAfter,) = perp.solvencyState();

//         assertEq(perp.ownerOf(makerPosId), MAKER_HOLDER);
//         assertGt(outstandingAfter, outstandingBefore);
//         assertLt(insuranceAfter, insuranceBefore);
//         assertEq(perp.ownerOf(survivorTakerPosId), makeAddr("survivorHolder"));
//     }
// }
