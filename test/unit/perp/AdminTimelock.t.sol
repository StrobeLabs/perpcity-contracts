// // SPDX-License-Identifier: GPL-3.0-or-later
// pragma solidity 0.8.30;

// import {Base} from "../Base.sol";
// import "../../src/libraries/Errors.sol";
// import "../../src/libraries/SharedStructs.sol";
// import {Perp} from "../../src/Perp.sol";
// import {Pricing} from "../../src/modules/Pricing.sol";
// import {Fees} from "../../src/modules/Fees.sol";
// import {Ownable} from "@solady/src/auth/Ownable.sol";
// import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";
// import {IPricing} from "../../src/interfaces/modules/IPricing.sol";
// import {IFees} from "../../src/interfaces/modules/IFees.sol";

// contract AdminTimelockTest is Base {
//     uint256 internal constant TIMELOCK = 1 days;

//     function test_setPricingModule_requiresTimelockAndUpdatesModule() public {
//         (, Perp perp,) = deployBeaconAndPerp();
//         IPricing newPricing = IPricing(address(new Pricing()));

//         _setTimelock(perp, TIMELOCK);

//         bytes memory data = abi.encodeCall(Perp.setPricingModule, newPricing);
//         vm.prank(FEE_RECIPIENT);
//         perp.submit(data);

//         vm.expectRevert(TimelockNotExpired.selector);
//         perp.setPricingModule(newPricing);

//         vm.warp(block.timestamp + TIMELOCK);
//         perp.setPricingModule(newPricing);

//         (,,,,, IPricing storedPricing) = perp.modules();
//         assertEq(address(storedPricing), address(newPricing));
//         assertEq(perp.executableAt(data), 0);
//     }

//     function test_revoke_cancelsPendingAction() public {
//         (, Perp perp,) = deployBeaconAndPerp();
//         IBeacon newBeacon = deployUnregisteredBeacon();

//         _setTimelock(perp, TIMELOCK);

//         bytes memory data = abi.encodeCall(Perp.setBeacon, newBeacon);
//         vm.prank(FEE_RECIPIENT);
//         perp.submit(data);

//         vm.prank(FEE_RECIPIENT);
//         perp.revoke(data);

//         vm.warp(block.timestamp + TIMELOCK);
//         vm.expectRevert(DataNotTimelocked.selector);
//         perp.setBeacon(newBeacon);
//     }

//     function test_sameSelectorDifferentCalldata_areIndependent() public {
//         (, Perp perp,) = deployBeaconAndPerp();
//         IPricing pricingA = IPricing(address(new Pricing()));
//         IPricing pricingB = IPricing(address(new Pricing()));

//         _setTimelock(perp, TIMELOCK);

//         bytes memory dataA = abi.encodeCall(Perp.setPricingModule, pricingA);
//         bytes memory dataB = abi.encodeCall(Perp.setPricingModule, pricingB);

//         vm.startPrank(FEE_RECIPIENT);
//         perp.submit(dataA);
//         perp.submit(dataB);
//         perp.revoke(dataA);
//         vm.stopPrank();

//         vm.warp(block.timestamp + TIMELOCK);
//         perp.setPricingModule(pricingB);

//         (,,,,, IPricing storedPricing) = perp.modules();
//         assertEq(address(storedPricing), address(pricingB));
//         assertEq(perp.executableAt(dataA), 0);
//         assertEq(perp.executableAt(dataB), 0);
//     }

//     function test_nonOwner_canExecuteAfterExpiry() public {
//         (, Perp perp,) = deployBeaconAndPerp();
//         IFees newFees = IFees(address(new Fees()));

//         _setTimelock(perp, TIMELOCK);

//         bytes memory data = abi.encodeCall(Perp.setFeesModule, newFees);
//         vm.prank(FEE_RECIPIENT);
//         perp.submit(data);

//         vm.warp(block.timestamp + TIMELOCK);
//         vm.prank(OPEN_TAKER_CALLER);
//         perp.setFeesModule(newFees);

//         (, IFees storedFees,,,,) = perp.modules();
//         assertEq(address(storedFees), address(newFees));
//     }

//     function test_setTimelock_isItselfTimelocked() public {
//         (, Perp perp,) = deployBeaconAndPerp();

//         bytes memory zeroDelayData = abi.encodeCall(Perp.setTimelock, TIMELOCK);
//         vm.prank(FEE_RECIPIENT);
//         perp.submit(zeroDelayData);
//         perp.setTimelock(TIMELOCK);
//         assertEq(perp.timelock(), TIMELOCK);

//         uint256 newTimelock = 2 days;
//         bytes memory delayedData = abi.encodeCall(Perp.setTimelock, newTimelock);
//         vm.prank(FEE_RECIPIENT);
//         perp.submit(delayedData);

//         vm.expectRevert(TimelockNotExpired.selector);
//         perp.setTimelock(newTimelock);

//         vm.warp(block.timestamp + TIMELOCK);
//         perp.setTimelock(newTimelock);
//         assertEq(perp.timelock(), newTimelock);
//     }

//     function test_existingQueuedAction_keepsOriginalExecutableAtAfterTimelockChange() public {
//         (, Perp perp,) = deployBeaconAndPerp();
//         IFees newFees = IFees(address(new Fees()));

//         _setTimelock(perp, TIMELOCK);

//         bytes memory feesData = abi.encodeCall(Perp.setFeesModule, newFees);
//         vm.prank(FEE_RECIPIENT);
//         perp.submit(feesData);
//         uint256 originalExecutableAt = perp.executableAt(feesData);

//         bytes memory timelockData = abi.encodeCall(Perp.setTimelock, 2 days);
//         vm.prank(FEE_RECIPIENT);
//         perp.submit(timelockData);

//         vm.warp(block.timestamp + TIMELOCK);
//         perp.setTimelock(2 days);

//         assertEq(perp.executableAt(feesData), originalExecutableAt);
//         perp.setFeesModule(newFees);

//         (, IFees storedFees,,,,) = perp.modules();
//         assertEq(address(storedFees), address(newFees));
//     }

//     function test_abdicate_preventsExecutionOfPreviouslyQueuedAction() public {
//         (, Perp perp,) = deployBeaconAndPerp();
//         IPricing newPricing = IPricing(address(new Pricing()));

//         _setTimelock(perp, TIMELOCK);

//         bytes memory setPricingData = abi.encodeCall(Perp.setPricingModule, newPricing);
//         bytes memory abdicateData = abi.encodeCall(Perp.abdicate, Perp.setPricingModule.selector);

//         vm.startPrank(FEE_RECIPIENT);
//         perp.submit(setPricingData);
//         perp.submit(abdicateData);
//         vm.stopPrank();

//         vm.warp(block.timestamp + TIMELOCK);
//         perp.abdicate(Perp.setPricingModule.selector);

//         vm.expectRevert(Abdicated.selector);
//         perp.setPricingModule(newPricing);
//     }

//     function test_abdicatedSelector_cannotBeRestoredByNewSubmission() public {
//         (, Perp perp,) = deployBeaconAndPerp();
//         IFees newFees = IFees(address(new Fees()));

//         _setTimelock(perp, TIMELOCK);

//         bytes memory abdicateData = abi.encodeCall(Perp.abdicate, Perp.setFeesModule.selector);
//         vm.prank(FEE_RECIPIENT);
//         perp.submit(abdicateData);

//         vm.warp(block.timestamp + TIMELOCK);
//         perp.abdicate(Perp.setFeesModule.selector);

//         bytes memory setFeesData = abi.encodeCall(Perp.setFeesModule, newFees);
//         vm.prank(FEE_RECIPIENT);
//         perp.submit(setFeesData);

//         vm.warp(perp.executableAt(setFeesData));
//         vm.expectRevert(Abdicated.selector);
//         perp.setFeesModule(newFees);
//     }

//     function test_submit_reverts_forNonOwner_andTransferOwnershipIsImmediate() public {
//         (, Perp perp,) = deployBeaconAndPerp();
//         address newOwner = makeAddr("newOwner");
//         bytes memory data = abi.encodeCall(Perp.setTimelock, TIMELOCK);

//         vm.expectRevert(Ownable.Unauthorized.selector);
//         vm.prank(OPEN_TAKER_CALLER);
//         perp.submit(data);

//         vm.prank(FEE_RECIPIENT);
//         perp.transferOwnership(newOwner);

//         assertEq(perp.owner(), newOwner);

//         vm.expectRevert(Ownable.Unauthorized.selector);
//         vm.prank(FEE_RECIPIENT);
//         perp.submit(data);

//         vm.prank(newOwner);
//         perp.submit(data);
//     }

//     function _setTimelock(Perp perp, uint256 newTimelock) internal {
//         bytes memory data = abi.encodeCall(Perp.setTimelock, newTimelock);
//         vm.prank(FEE_RECIPIENT);
//         perp.submit(data);
//         perp.setTimelock(newTimelock);
//     }
// }
