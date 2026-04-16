// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../Base.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";
import {IModuleRegistry} from "../../src/interfaces/IModuleRegistry.sol";

contract RegisterModuleTest is Base {
    function test_registerModule() public {
        vm.prank(owner);
        moduleRegistry.registerModule(IModuleRegistry.Module.Pricing, address(pricing));
        assert(moduleRegistry.modules(IModuleRegistry.Module.Pricing, address(pricing)));

        vm.prank(owner);
        moduleRegistry.registerModule(IModuleRegistry.Module.Funding, address(funding));
        assert(moduleRegistry.modules(IModuleRegistry.Module.Funding, address(funding)));

        vm.prank(owner);
        moduleRegistry.registerModule(IModuleRegistry.Module.Fees, address(fees));
        assert(moduleRegistry.modules(IModuleRegistry.Module.Fees, address(fees)));

        vm.prank(owner);
        moduleRegistry.registerModule(IModuleRegistry.Module.MarginRatios, address(marginRatios));
        assert(moduleRegistry.modules(IModuleRegistry.Module.MarginRatios, address(marginRatios)));

        vm.prank(owner);
        moduleRegistry.registerModule(IModuleRegistry.Module.PriceImpact, address(priceImpact));
        assert(moduleRegistry.modules(IModuleRegistry.Module.PriceImpact, address(priceImpact)));
    }

    function test_registerModule_reverts_Unauthorized() public {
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

    function test_registerModule_emits_ModuleRegistered() public {
        vm.expectEmit(address(moduleRegistry));
        emit IModuleRegistry.ModuleRegistered(IModuleRegistry.Module.PriceImpact, address(priceImpact));

        vm.prank(owner);
        moduleRegistry.registerModule(IModuleRegistry.Module.PriceImpact, address(priceImpact));
    }
}
