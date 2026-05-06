// // SPDX-License-Identifier: GPL-3.0-or-later
// pragma solidity 0.8.30;

// import {Base} from "../Base.sol";
// import {Perp} from "../../src/Perp.sol";
// import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
// import {USDC} from "../../src/libraries/Constants.sol";
// import "../../src/libraries/SharedStructs.sol";
// import {Ownable} from "@solady/src/auth/Ownable.sol";

// contract CollectFeesTest is Base {
//     function test_collectFees_success_transfers_creator_fees_to_market_owner() public {
//         (, Perp perp,) = deployBeaconAndPerp();
//         openMaker(perp);

//         deal(USDC, OPEN_TAKER_CALLER, TAKER_MARGIN);
//         vm.startPrank(OPEN_TAKER_CALLER);
//         SafeTransferLib.safeApprove(USDC, address(perp), TAKER_MARGIN);
//         perp.openTaker(
//             OpenTakerParams({
//                 holder: TAKER_HOLDER, margin: TAKER_MARGIN, perpDelta: TAKER_LONG_PERP_DELTA, amt1Limit: MAX_AMT1_IN
//             })
//         );
//         vm.stopPrank();

//         (, uint80 creatorFees,) = perp.feeFund();
//         uint256 recipientBalanceBefore = SafeTransferLib.balanceOf(USDC, FEE_RECIPIENT);

//         vm.prank(FEE_RECIPIENT);
//         perp.collectCreatorFees(FEE_RECIPIENT);

//         (, uint80 creatorFeesAfter,) = perp.feeFund();
//         assertEq(creatorFeesAfter, 0);
//         assertEq(SafeTransferLib.balanceOf(USDC, FEE_RECIPIENT), recipientBalanceBefore + creatorFees);
//     }

//     function test_collectFees_reverts_for_non_owner() public {
//         (, Perp perp,) = deployBeaconAndPerp();

//         vm.expectRevert(Ownable.Unauthorized.selector);
//         vm.prank(OPEN_TAKER_CALLER);
//         perp.collectCreatorFees(OPEN_TAKER_CALLER);
//     }
// }
