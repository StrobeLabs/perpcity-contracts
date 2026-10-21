// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../Base.sol";
import {Ownable} from "solady/src/auth/Ownable.sol";
import {IModuleRegistry} from "src/interfaces/IModuleRegistry.sol";

contract RegisterModuleTest is Base {
    function test_registerModule_Reverts_Unauthorized() public {
        vm.expectRevert(Ownable.Unauthorized.selector);
        moduleRegistry.registerModule(IModuleRegistry.Module.Pricing, address(pricing));

        vm.expectRevert(Ownable.Unauthorized.selector);
        moduleRegistry.registerModule(IModuleRegistry.Module.Funding, address(funding));

        vm.expectRevert(Ownable.Unauthorized.selector);
        moduleRegistry.registerModule(IModuleRegistry.Module.Fees, address(fees));

        vm.expectRevert(Ownable.Unauthorized.selector);
        moduleRegistry.registerModule(IModuleRegistry.Module.MarginRatios, address(marginRatios));

        vm.expectRevert(Ownable.Unauthorized.selector);
        moduleRegistry.registerModule(IModuleRegistry.Module.PriceImpact, address(priceImpact));
    }

    function test_unregisterModule_Reverts_Unauthorized() public {
        vm.prank(users.owner);
        moduleRegistry.registerModule(IModuleRegistry.Module.Pricing, address(pricing));

        vm.expectRevert(Ownable.Unauthorized.selector);
        moduleRegistry.unregisterModule(IModuleRegistry.Module.Pricing, address(pricing));
    }

    function test_registerModule() public {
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

    function test_unregisterModule() public {
        vm.prank(users.owner);
        moduleRegistry.registerModule(IModuleRegistry.Module.Pricing, address(pricing));
        assertTrue(moduleRegistry.modules(IModuleRegistry.Module.Pricing, address(pricing)));

        vm.expectEmit(true, true, true, true, address(moduleRegistry));
        emit IModuleRegistry.ModuleUnregistered(IModuleRegistry.Module.Pricing, address(pricing));
        vm.prank(users.owner);
        moduleRegistry.unregisterModule(IModuleRegistry.Module.Pricing, address(pricing));

        assertFalse(moduleRegistry.modules(IModuleRegistry.Module.Pricing, address(pricing)));
    }
}
