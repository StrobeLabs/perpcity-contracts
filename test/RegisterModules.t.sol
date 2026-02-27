// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Module} from "../src/interfaces/IPerpManager.sol";
import {PerpManagerTestBase} from "./base/PerpManagerTestBase.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";

contract RegisterModulesTest is PerpManagerTestBase {
    function test_RegisterModule() public {
        // Test Fees module
        assert(!perpManager.isModuleRegistered(Module.Fees, address(fees)));
        vm.prank(owner);
        perpManager.registerModule(Module.Fees, address(fees));
        assert(perpManager.isModuleRegistered(Module.Fees, address(fees)));

        // Test MarginRatios module
        assert(!perpManager.isModuleRegistered(Module.MarginRatios, address(marginRatios)));
        vm.prank(owner);
        perpManager.registerModule(Module.MarginRatios, address(marginRatios));
        assert(perpManager.isModuleRegistered(Module.MarginRatios, address(marginRatios)));

        // Test LockupPeriod module
        assert(!perpManager.isModuleRegistered(Module.LockupPeriod, address(lockup)));
        vm.prank(owner);
        perpManager.registerModule(Module.LockupPeriod, address(lockup));
        assert(perpManager.isModuleRegistered(Module.LockupPeriod, address(lockup)));

        // Test SqrtPriceImpactLimit module
        assert(!perpManager.isModuleRegistered(Module.SqrtPriceImpactLimit, address(sqrtPriceImpactLimit)));
        vm.prank(owner);
        perpManager.registerModule(Module.SqrtPriceImpactLimit, address(sqrtPriceImpactLimit));
        assert(perpManager.isModuleRegistered(Module.SqrtPriceImpactLimit, address(sqrtPriceImpactLimit)));
    }

    function testFuzz_RegisterModule_Reverts_Unauthorized(address caller) public {
        vm.assume(caller != owner);

        vm.expectRevert(Ownable.Unauthorized.selector);
        vm.prank(caller);
        perpManager.registerModule(Module.Fees, address(fees));

        vm.expectRevert(Ownable.Unauthorized.selector);
        vm.prank(caller);
        perpManager.registerModule(Module.MarginRatios, address(marginRatios));

        vm.expectRevert(Ownable.Unauthorized.selector);
        vm.prank(caller);
        perpManager.registerModule(Module.LockupPeriod, address(lockup));

        vm.expectRevert(Ownable.Unauthorized.selector);
        vm.prank(caller);
        perpManager.registerModule(Module.SqrtPriceImpactLimit, address(sqrtPriceImpactLimit));
    }
}
