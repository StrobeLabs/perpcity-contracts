// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../Base.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";
import {IPerpFactory} from "../../src/interfaces/IPerpFactory.sol";

contract RegisterModuleTest is Base {
    function test_registerModule() public {
        vm.prank(owner);
        perpFactory.registerModule(IPerpFactory.Module.Pricing, address(pricing));
        assert(perpFactory.modules(IPerpFactory.Module.Pricing, address(pricing)));

        vm.prank(owner);
        perpFactory.registerModule(IPerpFactory.Module.Funding, address(funding));
        assert(perpFactory.modules(IPerpFactory.Module.Funding, address(funding)));

        vm.prank(owner);
        perpFactory.registerModule(IPerpFactory.Module.Fees, address(fees));
        assert(perpFactory.modules(IPerpFactory.Module.Fees, address(fees)));

        vm.prank(owner);
        perpFactory.registerModule(IPerpFactory.Module.MarginRatios, address(marginRatios));
        assert(perpFactory.modules(IPerpFactory.Module.MarginRatios, address(marginRatios)));

        vm.prank(owner);
        perpFactory.registerModule(IPerpFactory.Module.PriceImpact, address(priceImpact));
        assert(perpFactory.modules(IPerpFactory.Module.PriceImpact, address(priceImpact)));
    }

    function test_registerModule_reverts_Unauthorized() public {
        vm.expectRevert(Ownable.Unauthorized.selector);
        perpFactory.registerModule(IPerpFactory.Module.Pricing, address(pricing));

        vm.expectRevert(Ownable.Unauthorized.selector);
        perpFactory.registerModule(IPerpFactory.Module.Funding, address(funding));

        vm.expectRevert(Ownable.Unauthorized.selector);
        perpFactory.registerModule(IPerpFactory.Module.Fees, address(fees));

        vm.expectRevert(Ownable.Unauthorized.selector);
        perpFactory.registerModule(IPerpFactory.Module.MarginRatios, address(marginRatios));

        vm.expectRevert(Ownable.Unauthorized.selector);
        perpFactory.registerModule(IPerpFactory.Module.PriceImpact, address(priceImpact));
    }

    function test_registerModule_emits_ModuleRegistered() public {
        vm.expectEmit(address(perpFactory));
        emit IPerpFactory.ModuleRegistered(IPerpFactory.Module.PriceImpact, address(priceImpact));

        vm.prank(owner);
        perpFactory.registerModule(IPerpFactory.Module.PriceImpact, address(priceImpact));
    }
}
