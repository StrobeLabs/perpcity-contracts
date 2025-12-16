// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {PerpManagerTestBase} from "./base/PerpManagerTestBase.sol";
import {IPerpManager} from "../src/interfaces/IPerpManager.sol";
import {MIN_STARTING_SQRT_PRICE_X96, MAX_STARTING_SQRT_PRICE_X96} from "../src/libraries/Constants.sol";
import {IBeacon} from "../src/interfaces/beacons/IBeacon.sol";

contract CreatePerpTest is PerpManagerTestBase {
    /// @dev beacon and modules are always registered in this test
    function testFuzz_CreatePerp() public {
        
    }

    function test_CreatePerp_Reverts_BeaconNotRegistered() public {
        uint256 initialIndexX96 = vm.randomUint();
        uint16 initialCardinalityCap = uint16(vm.randomUint(0, type(uint16).max));
        address beacon = address(deployBeacon(initialIndexX96, initialCardinalityCap));
        
        vm.startPrank(owner);
        perpManager.registerFeesModule(fees);
        perpManager.registerMarginRatiosModule(marginRatios);
        perpManager.registerLockupPeriodModule(lockup);
        perpManager.registerSqrtPriceImpactLimitModule(sqrtPriceImpactLimit);
        vm.stopPrank();

        address perpCreator = vm.randomAddress();
        uint160 startingSqrtPriceX96 = uint160(vm.randomUint(MIN_STARTING_SQRT_PRICE_X96, MAX_STARTING_SQRT_PRICE_X96));

        vm.expectRevert(IPerpManager.BeaconNotRegistered.selector);
        
        vm.prank(perpCreator);
        perpManager.createPerp(IPerpManager.CreatePerpParams({
            beacon: beacon,
            fees: fees,
            marginRatios: marginRatios,
            lockupPeriod: lockup,
            sqrtPriceImpactLimit: sqrtPriceImpactLimit,
            startingSqrtPriceX96: startingSqrtPriceX96
        }));
    }

    function test_CreatePerp_Reverts_FeesNotRegistered() public {
        uint256 initialIndexX96 = vm.randomUint();
        uint16 initialCardinalityCap = uint16(vm.randomUint(0, type(uint16).max));
        address beacon = address(deployBeacon(initialIndexX96, initialCardinalityCap));

        vm.startPrank(owner);
        beaconRegistry.registerBeacon(IBeacon(beacon));
        perpManager.registerMarginRatiosModule(marginRatios);
        perpManager.registerLockupPeriodModule(lockup);
        perpManager.registerSqrtPriceImpactLimitModule(sqrtPriceImpactLimit);
        vm.stopPrank();

        address perpCreator = vm.randomAddress();
        uint160 startingSqrtPriceX96 = uint160(vm.randomUint(MIN_STARTING_SQRT_PRICE_X96, MAX_STARTING_SQRT_PRICE_X96));

        vm.expectRevert(IPerpManager.FeesNotRegistered.selector);
        
        vm.prank(perpCreator);
        perpManager.createPerp(IPerpManager.CreatePerpParams({
            beacon: beacon,
            fees: fees,
            marginRatios: marginRatios,
            lockupPeriod: lockup,
            sqrtPriceImpactLimit: sqrtPriceImpactLimit,
            startingSqrtPriceX96: startingSqrtPriceX96
        }));
    }

    function test_CreatePerp_Reverts_MarginRatiosNotRegistered() public {
        uint256 initialIndexX96 = vm.randomUint();
        uint16 initialCardinalityCap = uint16(vm.randomUint(0, type(uint16).max));
        address beacon = address(deployBeacon(initialIndexX96, initialCardinalityCap));
        
        vm.startPrank(owner);
        beaconRegistry.registerBeacon(IBeacon(beacon));
        perpManager.registerFeesModule(fees);
        perpManager.registerLockupPeriodModule(lockup);
        perpManager.registerSqrtPriceImpactLimitModule(sqrtPriceImpactLimit);
        vm.stopPrank();

        address perpCreator = vm.randomAddress();
        uint160 startingSqrtPriceX96 = uint160(vm.randomUint(MIN_STARTING_SQRT_PRICE_X96, MAX_STARTING_SQRT_PRICE_X96));

        vm.expectRevert(IPerpManager.MarginRatiosNotRegistered.selector);
        
        vm.prank(perpCreator);
        perpManager.createPerp(IPerpManager.CreatePerpParams({
            beacon: beacon,
            fees: fees,
            marginRatios: marginRatios,
            lockupPeriod: lockup,
            sqrtPriceImpactLimit: sqrtPriceImpactLimit,
            startingSqrtPriceX96: startingSqrtPriceX96
        }));
    }

    function test_CreatePerp_Reverts_LockupPeriodNotRegistered() public {
        uint256 initialIndexX96 = vm.randomUint();
        uint16 initialCardinalityCap = uint16(vm.randomUint(0, type(uint16).max));
        address beacon = address(deployBeacon(initialIndexX96, initialCardinalityCap));

        vm.startPrank(owner);
        beaconRegistry.registerBeacon(IBeacon(beacon));
        perpManager.registerFeesModule(fees);
        perpManager.registerMarginRatiosModule(marginRatios);
        perpManager.registerSqrtPriceImpactLimitModule(sqrtPriceImpactLimit);
        vm.stopPrank();

        address perpCreator = vm.randomAddress();
        uint160 startingSqrtPriceX96 = uint160(vm.randomUint(MIN_STARTING_SQRT_PRICE_X96, MAX_STARTING_SQRT_PRICE_X96));

        vm.expectRevert(IPerpManager.LockupPeriodNotRegistered.selector);
        
        vm.prank(perpCreator);
        perpManager.createPerp(IPerpManager.CreatePerpParams({
            beacon: beacon,
            fees: fees,
            marginRatios: marginRatios,
            lockupPeriod: lockup,
            sqrtPriceImpactLimit: sqrtPriceImpactLimit,
            startingSqrtPriceX96: startingSqrtPriceX96
        }));
    }
    
    function test_CreatePerp_Reverts_SqrtPriceImpactLimitNotRegistered() public {
        uint256 initialIndexX96 = vm.randomUint();
        uint16 initialCardinalityCap = uint16(vm.randomUint(0, type(uint16).max));
        address beacon = address(deployBeacon(initialIndexX96, initialCardinalityCap));

        vm.startPrank(owner);
        beaconRegistry.registerBeacon(IBeacon(beacon));
        perpManager.registerFeesModule(fees);
        perpManager.registerMarginRatiosModule(marginRatios);
        perpManager.registerLockupPeriodModule(lockup);
        vm.stopPrank();

        address perpCreator = vm.randomAddress();
        uint160 startingSqrtPriceX96 = uint160(vm.randomUint(MIN_STARTING_SQRT_PRICE_X96, MAX_STARTING_SQRT_PRICE_X96));

        vm.expectRevert(IPerpManager.SqrtPriceImpactLimitNotRegistered.selector);
        
        vm.prank(perpCreator);
        perpManager.createPerp(IPerpManager.CreatePerpParams({
            beacon: beacon,
            fees: fees,
            marginRatios: marginRatios,
            lockupPeriod: lockup,
            sqrtPriceImpactLimit: sqrtPriceImpactLimit,
            startingSqrtPriceX96: startingSqrtPriceX96
        }));
    }

    function test_CreatePerp_Reverts_StartingSqrtPriceTooLow() public {
        // TODO make utility for creating perp and only taking beacon and starting price as input (or generalie all this repeated code)
    }

    function test_CreatePerp_Reverts_StartingSqrtPriceTooHigh() public {

    }
}