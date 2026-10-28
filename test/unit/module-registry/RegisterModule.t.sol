// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { Ownable } from "solady/src/auth/Ownable.sol";
import { IModuleRegistry } from "src/interfaces/IModuleRegistry.sol";
import { ModuleRegistry } from "src/ModuleRegistry.sol";
import { Fees } from "src/modules/Fees.sol";
import { Funding } from "src/modules/Funding.sol";
import { MarginRatios } from "src/modules/MarginRatios.sol";
import { PriceImpact } from "src/modules/PriceImpact.sol";
import { Pricing } from "src/modules/Pricing.sol";

import { Defaults } from "../../utils/Defaults.sol";

contract RegisterModuleTest is Defaults {
    ModuleRegistry internal moduleRegistry;
    Fees internal fees;
    Funding internal funding;
    MarginRatios internal marginRatios;
    PriceImpact internal priceImpact;
    Pricing internal pricing;

    function setUp() public {
        createUsers();
        moduleRegistry = new ModuleRegistry(users.owner);
        fees = deployDynamicFees();
        funding = new Funding(users.owner, MAX_FUNDING_PER_DAY_PERCENT, FUNDING_RATE_MULTIPLIER);
        marginRatios = new MarginRatios(users.owner, TIMELOCK_DELAY, defaultMakerRatios(), defaultTakerRatios());
        priceImpact = new PriceImpact(users.owner, PRICE_IMPACT_BOUND);
        pricing = new Pricing(users.owner, MAX_PREMIUM_RATIO);
    }

    // Reverts

    function test_registerModule_Reverts_Unauthorized() public {
        vm.expectRevert(Ownable.Unauthorized.selector);
        vm.prank(users.attacker);
        moduleRegistry.registerModule(IModuleRegistry.Module.Pricing, address(pricing));

        vm.expectRevert(Ownable.Unauthorized.selector);
        vm.prank(users.attacker);
        moduleRegistry.registerModule(IModuleRegistry.Module.Funding, address(funding));

        vm.expectRevert(Ownable.Unauthorized.selector);
        vm.prank(users.attacker);
        moduleRegistry.registerModule(IModuleRegistry.Module.Fees, address(fees));

        vm.expectRevert(Ownable.Unauthorized.selector);
        vm.prank(users.attacker);
        moduleRegistry.registerModule(IModuleRegistry.Module.MarginRatios, address(marginRatios));

        vm.expectRevert(Ownable.Unauthorized.selector);
        vm.prank(users.attacker);
        moduleRegistry.registerModule(IModuleRegistry.Module.PriceImpact, address(priceImpact));
    }

    function test_unregisterModule_Reverts_Unauthorized() public {
        vm.prank(users.owner);
        moduleRegistry.registerModule(IModuleRegistry.Module.Pricing, address(pricing));

        vm.expectRevert(Ownable.Unauthorized.selector);
        vm.prank(users.attacker);
        moduleRegistry.unregisterModule(IModuleRegistry.Module.Pricing, address(pricing));
    }

    // Happy paths

    function test_registerModule_RegistersEachModuleType() public {
        assertFalse(moduleRegistry.modules(IModuleRegistry.Module.Pricing, address(pricing)));
        vm.expectEmit(address(moduleRegistry));
        emit IModuleRegistry.ModuleRegistered(IModuleRegistry.Module.Pricing, address(pricing));
        vm.prank(users.owner);
        moduleRegistry.registerModule(IModuleRegistry.Module.Pricing, address(pricing));
        assertTrue(moduleRegistry.modules(IModuleRegistry.Module.Pricing, address(pricing)));

        assertFalse(moduleRegistry.modules(IModuleRegistry.Module.Funding, address(funding)));
        vm.expectEmit(address(moduleRegistry));
        emit IModuleRegistry.ModuleRegistered(IModuleRegistry.Module.Funding, address(funding));
        vm.prank(users.owner);
        moduleRegistry.registerModule(IModuleRegistry.Module.Funding, address(funding));
        assertTrue(moduleRegistry.modules(IModuleRegistry.Module.Funding, address(funding)));

        assertFalse(moduleRegistry.modules(IModuleRegistry.Module.Fees, address(fees)));
        vm.expectEmit(address(moduleRegistry));
        emit IModuleRegistry.ModuleRegistered(IModuleRegistry.Module.Fees, address(fees));
        vm.prank(users.owner);
        moduleRegistry.registerModule(IModuleRegistry.Module.Fees, address(fees));
        assertTrue(moduleRegistry.modules(IModuleRegistry.Module.Fees, address(fees)));

        assertFalse(moduleRegistry.modules(IModuleRegistry.Module.MarginRatios, address(marginRatios)));
        vm.expectEmit(address(moduleRegistry));
        emit IModuleRegistry.ModuleRegistered(IModuleRegistry.Module.MarginRatios, address(marginRatios));
        vm.prank(users.owner);
        moduleRegistry.registerModule(IModuleRegistry.Module.MarginRatios, address(marginRatios));
        assertTrue(moduleRegistry.modules(IModuleRegistry.Module.MarginRatios, address(marginRatios)));

        assertFalse(moduleRegistry.modules(IModuleRegistry.Module.PriceImpact, address(priceImpact)));
        vm.expectEmit(address(moduleRegistry));
        emit IModuleRegistry.ModuleRegistered(IModuleRegistry.Module.PriceImpact, address(priceImpact));
        vm.prank(users.owner);
        moduleRegistry.registerModule(IModuleRegistry.Module.PriceImpact, address(priceImpact));
        assertTrue(moduleRegistry.modules(IModuleRegistry.Module.PriceImpact, address(priceImpact)));
    }

    function test_unregisterModule_RemovesRegisteredModule() public {
        vm.prank(users.owner);
        moduleRegistry.registerModule(IModuleRegistry.Module.Pricing, address(pricing));
        assertTrue(moduleRegistry.modules(IModuleRegistry.Module.Pricing, address(pricing)));

        vm.expectEmit(address(moduleRegistry));
        emit IModuleRegistry.ModuleUnregistered(IModuleRegistry.Module.Pricing, address(pricing));
        vm.prank(users.owner);
        moduleRegistry.unregisterModule(IModuleRegistry.Module.Pricing, address(pricing));

        assertFalse(moduleRegistry.modules(IModuleRegistry.Module.Pricing, address(pricing)));
    }

    function test_membership_LastWriteIsIsolatedAndFollowsCurrentOwner() public {
        vm.startPrank(users.owner);
        moduleRegistry.registerModule(IModuleRegistry.Module.Pricing, address(pricing));
        moduleRegistry.registerModule(IModuleRegistry.Module.Funding, address(pricing));
        moduleRegistry.registerModule(IModuleRegistry.Module.Pricing, address(funding));
        vm.stopPrank();

        vm.expectEmit(address(moduleRegistry));
        emit IModuleRegistry.ModuleRegistered(IModuleRegistry.Module.Pricing, address(pricing));
        vm.prank(users.owner);
        moduleRegistry.registerModule(IModuleRegistry.Module.Pricing, address(pricing));
        _assertIsolatedMembership(true);
        vm.expectEmit(address(moduleRegistry));
        emit IModuleRegistry.ModuleUnregistered(IModuleRegistry.Module.Pricing, address(pricing));
        vm.prank(users.owner);
        moduleRegistry.unregisterModule(IModuleRegistry.Module.Pricing, address(pricing));
        _assertIsolatedMembership(false);
        vm.expectEmit(address(moduleRegistry));
        emit IModuleRegistry.ModuleUnregistered(IModuleRegistry.Module.Pricing, address(pricing));
        vm.prank(users.owner);
        moduleRegistry.unregisterModule(IModuleRegistry.Module.Pricing, address(pricing));
        _assertIsolatedMembership(false);
        vm.prank(users.owner);
        moduleRegistry.transferOwnership(users.perpOwner);
        vm.expectRevert(Ownable.Unauthorized.selector);
        vm.prank(users.owner);
        moduleRegistry.registerModule(IModuleRegistry.Module.Pricing, address(pricing));
        vm.expectRevert(Ownable.Unauthorized.selector);
        vm.prank(users.owner);
        moduleRegistry.unregisterModule(IModuleRegistry.Module.Funding, address(pricing));
        _assertIsolatedMembership(false);

        vm.prank(users.perpOwner);
        moduleRegistry.registerModule(IModuleRegistry.Module.Pricing, address(pricing));
        _assertIsolatedMembership(true);
        vm.prank(users.perpOwner);
        moduleRegistry.unregisterModule(IModuleRegistry.Module.Pricing, address(pricing));
        _assertIsolatedMembership(false);
        assertEq(moduleRegistry.owner(), users.perpOwner, "membership writes changed authority");
    }

    function _assertIsolatedMembership(bool expected) internal view {
        assertEq(moduleRegistry.modules(IModuleRegistry.Module.Pricing, address(pricing)), expected);
        assertTrue(moduleRegistry.modules(IModuleRegistry.Module.Funding, address(pricing)), "same address, other type");
        assertTrue(moduleRegistry.modules(IModuleRegistry.Module.Pricing, address(funding)), "same type, other address");
        assertFalse(moduleRegistry.modules(IModuleRegistry.Module.Funding, address(funding)), "unwritten key changed");
    }
}
