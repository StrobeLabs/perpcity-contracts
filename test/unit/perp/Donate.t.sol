// // SPDX-License-Identifier: GPL-3.0-or-later
// pragma solidity 0.8.30;

// import {Base} from "../Base.sol";
// import {Perp} from "../../src/Perp.sol";
// import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
// import {USDC} from "../../src/libraries/Constants.sol";
// import {IModuleRegistry} from "../../src/interfaces/IModuleRegistry.sol";
// import {FlatFees, FlatMarginRatios, WidePriceImpact} from "../utils/PerpTestModules.sol";

// contract DonateTest is Base {
//     function test_donate_success_transfers_usdc_and_increments_insurance() public {
//         (, Perp perp,) = deployBeaconAndPerp();

//         address donor = makeAddr("donor");
//         uint128 amount = 25e6;

//         deal(USDC, donor, amount);

//         vm.startPrank(donor);
//         SafeTransferLib.safeApprove(USDC, address(perp), amount);
//         perp.donate(amount);
//         vm.stopPrank();

//         (uint80 insurance, uint80 creatorFees, uint80 protocolFees) = perp.feeFund();
//         assertEq(insurance, amount);
//         assertEq(creatorFees, 0);
//         assertEq(protocolFees, 0);
//         assertEq(SafeTransferLib.balanceOf(USDC, donor), 0);
//         assertEq(SafeTransferLib.balanceOf(USDC, address(perp)), amount);
//     }

//     function test_donate_repays_bad_debt_before_incrementing_insurance() public {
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

//         vm.prank(OPEN_MAKER_CALLER);
//         perp.liquidateTaker(victimPosId, OPEN_MAKER_CALLER);

//         (uint128 debtBefore,) = perp.solvencyState();
//         (, uint80 creatorFeesBefore, uint80 protocolFeesBefore) = perp.feeFund();
//         assertGt(debtBefore, 0);

//         address donor = makeAddr("donor");
//         uint128 amount = uint128(debtBefore + 25e6);
//         deal(USDC, donor, amount);

//         vm.startPrank(donor);
//         SafeTransferLib.safeApprove(USDC, address(perp), amount);
//         perp.donate(amount);
//         vm.stopPrank();

//         (uint80 insurance, uint80 creatorFeesAfter, uint80 protocolFeesAfter) = perp.feeFund();
//         (uint128 badDebtAfter,) = perp.solvencyState();
//         assertEq(badDebtAfter, 0);
//         assertEq(insurance, 25e6);
//         assertEq(creatorFeesAfter, creatorFeesBefore);
//         assertEq(protocolFeesAfter, protocolFeesBefore);
//     }
// }
