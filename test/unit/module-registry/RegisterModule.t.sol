// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";
import {IModuleRegistry} from "../../../src/interfaces/IModuleRegistry.sol";

contract RegisterModuleTest is Base {
    function test_registerModule() public {
        vm.prank(CORE_OWNER);
        MODULE_REGISTRY.registerModule(IModuleRegistry.Module.Pricing, address(PRICING));
        assert(MODULE_REGISTRY.modules(IModuleRegistry.Module.Pricing, address(PRICING)));

        vm.prank(CORE_OWNER);
        MODULE_REGISTRY.registerModule(IModuleRegistry.Module.Funding, address(FUNDING));
        assert(MODULE_REGISTRY.modules(IModuleRegistry.Module.Funding, address(FUNDING)));

        vm.prank(CORE_OWNER);
        MODULE_REGISTRY.registerModule(IModuleRegistry.Module.Fees, address(FEES));
        assert(MODULE_REGISTRY.modules(IModuleRegistry.Module.Fees, address(FEES)));

        vm.prank(CORE_OWNER);
        MODULE_REGISTRY.registerModule(IModuleRegistry.Module.MarginRatios, address(MARGIN_RATIOS));
        assert(MODULE_REGISTRY.modules(IModuleRegistry.Module.MarginRatios, address(MARGIN_RATIOS)));

        vm.prank(CORE_OWNER);
        MODULE_REGISTRY.registerModule(IModuleRegistry.Module.PriceImpact, address(PRICE_IMPACT));
        assert(MODULE_REGISTRY.modules(IModuleRegistry.Module.PriceImpact, address(PRICE_IMPACT)));
    }

    function test_registerModule_reverts_Unauthorized() public {
        vm.expectRevert(Ownable.Unauthorized.selector);
        MODULE_REGISTRY.registerModule(IModuleRegistry.Module.Pricing, address(PRICING));

        vm.expectRevert(Ownable.Unauthorized.selector);
        MODULE_REGISTRY.registerModule(IModuleRegistry.Module.Funding, address(FUNDING));

        vm.expectRevert(Ownable.Unauthorized.selector);
        MODULE_REGISTRY.registerModule(IModuleRegistry.Module.Fees, address(FEES));

        vm.expectRevert(Ownable.Unauthorized.selector);
        MODULE_REGISTRY.registerModule(IModuleRegistry.Module.MarginRatios, address(MARGIN_RATIOS));

        vm.expectRevert(Ownable.Unauthorized.selector);
        MODULE_REGISTRY.registerModule(IModuleRegistry.Module.PriceImpact, address(PRICE_IMPACT));
    }

    function test_unregisterModule() public {
        vm.prank(CORE_OWNER);
        MODULE_REGISTRY.registerModule(IModuleRegistry.Module.Pricing, address(PRICING));
        assertTrue(MODULE_REGISTRY.modules(IModuleRegistry.Module.Pricing, address(PRICING)));

        vm.expectEmit(true, true, true, true, address(MODULE_REGISTRY));
        emit IModuleRegistry.ModuleUnregistered(IModuleRegistry.Module.Pricing, address(PRICING));
        vm.prank(CORE_OWNER);
        MODULE_REGISTRY.unregisterModule(IModuleRegistry.Module.Pricing, address(PRICING));

        assertFalse(MODULE_REGISTRY.modules(IModuleRegistry.Module.Pricing, address(PRICING)));
    }

    function test_unregisterModule_reverts_Unauthorized() public {
        vm.prank(CORE_OWNER);
        MODULE_REGISTRY.registerModule(IModuleRegistry.Module.Pricing, address(PRICING));

        vm.expectRevert(Ownable.Unauthorized.selector);
        MODULE_REGISTRY.unregisterModule(IModuleRegistry.Module.Pricing, address(PRICING));

        // approval unchanged after the reverted unauthorized call
        assertTrue(MODULE_REGISTRY.modules(IModuleRegistry.Module.Pricing, address(PRICING)));
    }
}
