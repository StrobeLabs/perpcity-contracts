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
        address beacon = environment(Environment({
            initialBeaconIndexX96: vm.randomUint(),
            initialBeaconCardinalityCap: uint16(vm.randomUint(0, type(uint16).max)),
            registerBeacon: false,
            registerFees: true,
            registerMarginRatios: true,
            registerLockup: true,
            registerSqrtPriceImpactLimit: true
        }));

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
        address beacon = environment(Environment({
            initialBeaconIndexX96: vm.randomUint(),
            initialBeaconCardinalityCap: uint16(vm.randomUint(0, type(uint16).max)),
            registerBeacon: true,
            registerFees: false,
            registerMarginRatios: true,
            registerLockup: true,
            registerSqrtPriceImpactLimit: true
        }));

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
        address beacon = environment(Environment({
            initialBeaconIndexX96: vm.randomUint(),
            initialBeaconCardinalityCap: uint16(vm.randomUint(0, type(uint16).max)),
            registerBeacon: true,
            registerFees: true,
            registerMarginRatios: false,
            registerLockup: true,
            registerSqrtPriceImpactLimit: true
        }));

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
        address beacon = environment(Environment({
            initialBeaconIndexX96: vm.randomUint(),
            initialBeaconCardinalityCap: uint16(vm.randomUint(0, type(uint16).max)),
            registerBeacon: true,
            registerFees: true,
            registerMarginRatios: true,
            registerLockup: false,
            registerSqrtPriceImpactLimit: true
        }));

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
        address beacon = environment(Environment({
            initialBeaconIndexX96: vm.randomUint(),
            initialBeaconCardinalityCap: uint16(vm.randomUint(0, type(uint16).max)),
            registerBeacon: true,
            registerFees: true,
            registerMarginRatios: true,
            registerLockup: true,
            registerSqrtPriceImpactLimit: false
        }));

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
        address beacon = environment(Environment({
            initialBeaconIndexX96: vm.randomUint(),
            initialBeaconCardinalityCap: uint16(vm.randomUint(0, type(uint16).max)),
            registerBeacon: true,
            registerFees: true,
            registerMarginRatios: true,
            registerLockup: true,
            registerSqrtPriceImpactLimit: true
        }));

        address perpCreator = vm.randomAddress();
        uint160 startingSqrtPriceX96 = uint160(vm.randomUint(0, MIN_STARTING_SQRT_PRICE_X96 - 1));

        vm.expectRevert(IPerpManager.StartingSqrtPriceTooLow.selector);
        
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

    function test_CreatePerp_Reverts_StartingSqrtPriceTooHigh() public {
        address beacon = environment(Environment({
            initialBeaconIndexX96: vm.randomUint(),
            initialBeaconCardinalityCap: uint16(vm.randomUint(0, type(uint16).max)),
            registerBeacon: true,
            registerFees: true,
            registerMarginRatios: true,
            registerLockup: true,
            registerSqrtPriceImpactLimit: true
        }));

        address perpCreator = vm.randomAddress();
        uint160 startingSqrtPriceX96 = uint160(vm.randomUint(MAX_STARTING_SQRT_PRICE_X96 + 1, type(uint160).max));

        vm.expectRevert(IPerpManager.StartingSqrtPriceTooHigh.selector);
        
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
}