// // SPDX-License-Identifier: GPL-3.0-or-later
// pragma solidity 0.8.30;

// import {Base} from "../Base.sol";
// import "../../src/libraries/Errors.sol";
// import "../../src/libraries/SharedStructs.sol";
// import {IModuleRegistry} from "../../src/interfaces/IModuleRegistry.sol";
// import {Perp} from "../../src/Perp.sol";
// import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
// import {USDC} from "../../src/libraries/Constants.sol";
// import {WidePriceImpact, FlatFees, FlatMarginRatios} from "../utils/PerpTestModules.sol";

// contract AdjustTakerTest is Base {
//     function test_adjustTaker_reverts_UnauthorizedCaller() public {
//         (, Perp perp,) = deployBeaconAndPerp();
//         openMaker(perp);

//         deal(USDC, OPEN_TAKER_CALLER, TAKER_MARGIN);
//         vm.startPrank(OPEN_TAKER_CALLER);
//         SafeTransferLib.safeApprove(USDC, address(perp), TAKER_MARGIN);
//         uint256 posId = perp.openTaker(
//             OpenTakerParams({
//                 holder: TAKER_HOLDER, margin: TAKER_MARGIN, perpDelta: TAKER_LONG_PERP_DELTA, amt1Limit: MAX_AMT1_IN
//             })
//         );
//         vm.stopPrank();

//         vm.expectRevert(UnauthorizedCaller.selector);
//         vm.prank(OPEN_MAKER_CALLER);
//         perp.adjustTaker(AdjustTakerParams({posId: posId, marginDelta: 0, perpDelta: 1, amt1Limit: MAX_AMT1_IN}));
//     }

//     function test_adjustTaker_success_adds_margin() public {
//         (, Perp perp,) = deployBeaconAndPerp();
//         openMaker(perp);

//         deal(USDC, TAKER_HOLDER, TAKER_MARGIN + 5e6);
//         vm.startPrank(TAKER_HOLDER);
//         SafeTransferLib.safeApprove(USDC, address(perp), TAKER_MARGIN + 5e6);
//         uint256 posId = perp.openTaker(
//             OpenTakerParams({
//                 holder: TAKER_HOLDER, margin: TAKER_MARGIN, perpDelta: TAKER_LONG_PERP_DELTA, amt1Limit: MAX_AMT1_IN
//             })
//         );
//         perp.adjustTaker(AdjustTakerParams({posId: posId, marginDelta: 5e6, perpDelta: 1, amt1Limit: MAX_AMT1_IN}));
//         vm.stopPrank();

//         Position memory pos = position(perp, posId);
//         assertGt(pos.margin, 9769481);
//     }

//     function test_adjustTaker_success_increases_size_and_open_interest() public {
//         (, Perp perp,) = deployBeaconAndPerp();
//         openMaker(perp);

//         deal(USDC, TAKER_HOLDER, 20e6);
//         vm.startPrank(TAKER_HOLDER);
//         SafeTransferLib.safeApprove(USDC, address(perp), 20e6);
//         uint256 posId = perp.openTaker(
//             OpenTakerParams({
//                 holder: TAKER_HOLDER, margin: TAKER_MARGIN, perpDelta: TAKER_LONG_PERP_DELTA, amt1Limit: MAX_AMT1_IN
//             })
//         );
//         perp.adjustTaker(AdjustTakerParams({posId: posId, marginDelta: 5e6, perpDelta: 0.1e6, amt1Limit: MAX_AMT1_IN}));
//         vm.stopPrank();

//         Position memory pos = position(perp, posId);
//         assertEq(pos.delta.amount0(), 0.5e6);

//         (uint128 longOi, uint128 shortOi) = perp.openInterest();
//         assertEq(longOi, 0.5e6);
//         assertEq(shortOi, 0);
//     }

//     function test_adjustTaker_success_reduces_position_without_closing() public {
//         WidePriceImpact priceImpact_ = new WidePriceImpact();

//         vm.prank(owner);
//         moduleRegistry.registerModule(IModuleRegistry.Module.PriceImpact, address(priceImpact_));

//         (, Perp perp,) = deployBeaconAndPerp(pricing, funding, fees, marginRatios, priceImpact_);
//         openMaker(perp);

//         deal(USDC, TAKER_HOLDER, TAKER_MARGIN);
//         vm.startPrank(TAKER_HOLDER);
//         SafeTransferLib.safeApprove(USDC, address(perp), TAKER_MARGIN);
//         uint256 posId = perp.openTaker(
//             OpenTakerParams({
//                 holder: TAKER_HOLDER, margin: TAKER_MARGIN, perpDelta: MEDIUM_LONG_PERP_DELTA, amt1Limit: MAX_AMT1_IN
//             })
//         );
//         perp.adjustTaker(
//             AdjustTakerParams({posId: posId, marginDelta: 0, perpDelta: -TAKER_LONG_PERP_DELTA, amt1Limit: 0})
//         );
//         vm.stopPrank();

//         Position memory pos = position(perp, posId);
//         assertEq(pos.delta.amount0(), TAKER_LONG_PERP_DELTA);

//         (uint128 longOi, uint128 shortOi) = perp.openInterest();
//         assertEq(longOi, uint128(uint256(TAKER_LONG_PERP_DELTA)));
//         assertEq(shortOi, 0);
//     }

//     function test_adjustTaker_success_handles_short_position_adjustment() public {
//         (, Perp perp,) = deployBeaconAndPerp();
//         openMaker(perp);

//         deal(USDC, TAKER_HOLDER, 20e6);
//         vm.startPrank(TAKER_HOLDER);
//         SafeTransferLib.safeApprove(USDC, address(perp), 20e6);
//         uint256 posId = perp.openTaker(
//             OpenTakerParams({
//                 holder: TAKER_HOLDER, margin: TAKER_MARGIN, perpDelta: TAKER_SHORT_PERP_DELTA, amt1Limit: 1
//             })
//         );
//         perp.adjustTaker(AdjustTakerParams({posId: posId, marginDelta: 5e6, perpDelta: -0.1e6, amt1Limit: 1}));
//         vm.stopPrank();

//         Position memory pos = position(perp, posId);
//         assertEq(pos.delta.amount0(), -0.5e6);

//         (uint128 longOi, uint128 shortOi) = perp.openInterest();
//         assertEq(longOi, 0);
//         assertEq(shortOi, 0.5e6);
//     }

//     function test_adjustTaker_updates_open_interest_when_crossing_zero() public {
//         (, Perp perp,) = deployBeaconAndPerp();
//         openMaker(perp);

//         deal(USDC, TAKER_HOLDER, 20e6);
//         vm.startPrank(TAKER_HOLDER);
//         SafeTransferLib.safeApprove(USDC, address(perp), 20e6);
//         uint256 posId = perp.openTaker(
//             OpenTakerParams({
//                 holder: TAKER_HOLDER, margin: TAKER_MARGIN, perpDelta: TAKER_LONG_PERP_DELTA, amt1Limit: MAX_AMT1_IN
//             })
//         );
//         perp.adjustTaker(AdjustTakerParams({posId: posId, marginDelta: 5e6, perpDelta: -0.8e6, amt1Limit: 1}));
//         vm.stopPrank();

//         Position memory pos = position(perp, posId);
//         assertEq(pos.delta.amount0(), -0.4e6);

//         (uint128 longOi, uint128 shortOi) = perp.openInterest();
//         assertEq(longOi, 0);
//         assertEq(shortOi, 0.4e6);
//     }

//     function test_adjustTaker_reverts_MarginTooLow_on_excess_withdrawal() public {
//         (, Perp perp,) = deployBeaconAndPerp();
//         openMaker(perp);

//         deal(USDC, OPEN_TAKER_CALLER, TAKER_MARGIN);
//         vm.startPrank(OPEN_TAKER_CALLER);
//         SafeTransferLib.safeApprove(USDC, address(perp), TAKER_MARGIN);
//         uint256 posId = perp.openTaker(
//             OpenTakerParams({
//                 holder: TAKER_HOLDER, margin: TAKER_MARGIN, perpDelta: TAKER_LONG_PERP_DELTA, amt1Limit: MAX_AMT1_IN
//             })
//         );
//         vm.stopPrank();

//         vm.expectRevert(MarginTooLow.selector);
//         vm.prank(TAKER_HOLDER);
//         perp.adjustTaker(AdjustTakerParams({posId: posId, marginDelta: -9e6, perpDelta: 1, amt1Limit: MAX_AMT1_IN}));
//     }

//     function test_adjustTaker_success_full_close_burns_position_and_zeroes_open_interest() public {
//         (, Perp perp,) = deployBeaconAndPerp();
//         openMaker(perp);

//         deal(USDC, OPEN_TAKER_CALLER, TAKER_MARGIN);
//         vm.startPrank(OPEN_TAKER_CALLER);
//         SafeTransferLib.safeApprove(USDC, address(perp), TAKER_MARGIN);
//         uint256 posId = perp.openTaker(
//             OpenTakerParams({
//                 holder: TAKER_HOLDER, margin: TAKER_MARGIN, perpDelta: TAKER_LONG_PERP_DELTA, amt1Limit: MAX_AMT1_IN
//             })
//         );
//         vm.stopPrank();

//         uint256 holderBalanceBefore = SafeTransferLib.balanceOf(USDC, TAKER_HOLDER);

//         vm.prank(TAKER_HOLDER);
//         perp.adjustTaker(
//             AdjustTakerParams({posId: posId, marginDelta: 0, perpDelta: -TAKER_LONG_PERP_DELTA, amt1Limit: 0})
//         );

//         vm.expectRevert();
//         perp.ownerOf(posId);

//         (uint128 longOi, uint128 shortOi) = perp.openInterest();
//         assertEq(longOi, 0);
//         assertEq(shortOi, 0);
//         assertGt(SafeTransferLib.balanceOf(USDC, TAKER_HOLDER), holderBalanceBefore);
//     }

//     function test_adjustTaker_withdrawal_fee_reduces_bad_debt_on_close() public {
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
//         uint256 survivorPosId =
//             openTaker(perp, makeAddr("survivorTaker"), makeAddr("survivorHolder"), 200e6, TAKER_LONG_PERP_DELTA);
//         openTaker(perp, makeAddr("pressureShort"), makeAddr("pressureShortHolder"), 300e6, LARGE_SHORT_PERP_DELTA);
//         openTaker(perp, makeAddr("pressureShort2"), makeAddr("pressureShortHolder2"), 200e6, MEDIUM_SHORT_PERP_DELTA);

//         address survivorOwner = perp.ownerOf(survivorPosId);

//         vm.prank(OPEN_MAKER_CALLER);
//         perp.liquidateTaker(victimPosId, OPEN_MAKER_CALLER);

//         (uint128 debtBefore,) = perp.solvencyState();
//         uint256 ownerBalanceBefore = SafeTransferLib.balanceOf(USDC, survivorOwner);

//         vm.prank(survivorOwner);
//         perp.adjustTaker(
//             AdjustTakerParams({posId: survivorPosId, marginDelta: 0, perpDelta: -TAKER_LONG_PERP_DELTA, amt1Limit: 0})
//         );

//         (uint128 badDebtAfter,) = perp.solvencyState();
//         assertLt(badDebtAfter, debtBefore);
//         assertGt(SafeTransferLib.balanceOf(USDC, survivorOwner), ownerBalanceBefore);
//     }
// }
