// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerpManager} from "../src/interfaces/IPerpManager.sol";
import {PerpManagerTestBase} from "./base/PerpManagerTestBase.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";

contract RegisterModulesTest is PerpManagerTestBase {
    /* FEES MODULE */

    function test_RegisterFeesModule() public {
        assert(!perpManager.isFeesRegistered(fees));

        vm.prank(owner);
        perpManager.registerFeesModule(fees);

        assert(perpManager.isFeesRegistered(fees));
    }

    function test_RegisterFeesModule_Reverts_Unauthorized() public {
        address caller = vm.randomAddress();
        vm.assume(caller != owner);

        vm.expectRevert(Ownable.Unauthorized.selector);

        vm.prank(caller);
        perpManager.registerFeesModule(fees);
    }

    function test_RegisterFeesModule_Reverts_ModuleAlreadyRegistered() public {
        vm.prank(owner);
        perpManager.registerFeesModule(fees);

        vm.expectRevert(IPerpManager.ModuleAlreadyRegistered.selector);

        vm.prank(owner);
        perpManager.registerFeesModule(fees);
    }

    /* MARGIN RATIOS MODULE */

    function test_RegisterMarginRatiosModule() public {
        assert(!perpManager.isMarginRatiosRegistered(marginRatios));

        vm.prank(owner);
        perpManager.registerMarginRatiosModule(marginRatios);

        assert(perpManager.isMarginRatiosRegistered(marginRatios));
    }

    function test_RegisterMarginRatiosModule_Reverts_Unauthorized() public {
        address caller = vm.randomAddress();
        vm.assume(caller != owner);

        vm.expectRevert(Ownable.Unauthorized.selector);

        vm.prank(caller);
        perpManager.registerMarginRatiosModule(marginRatios);
    }

    function test_RegisterMarginRatiosModule_Reverts_ModuleAlreadyRegistered() public {
        vm.prank(owner);
        perpManager.registerMarginRatiosModule(marginRatios);

        vm.expectRevert(IPerpManager.ModuleAlreadyRegistered.selector);

        vm.prank(owner);
        perpManager.registerMarginRatiosModule(marginRatios);
    }

    /* LOCKUP PERIOD MODULE */

    function test_RegisterLockupPeriodModule() public {
        assert(!perpManager.isLockupPeriodRegistered(lockup));

        vm.prank(owner);
        perpManager.registerLockupPeriodModule(lockup);

        assert(perpManager.isLockupPeriodRegistered(lockup));
    }

    function test_RegisterLockupPeriodModule_Reverts_Unauthorized() public {
        address caller = vm.randomAddress();
        vm.assume(caller != owner);

        vm.expectRevert(Ownable.Unauthorized.selector);

        vm.prank(caller);
        perpManager.registerLockupPeriodModule(lockup);
    }

    function test_RegisterLockupPeriodModule_Reverts_ModuleAlreadyRegistered() public {
        vm.prank(owner);
        perpManager.registerLockupPeriodModule(lockup);

        vm.expectRevert(IPerpManager.ModuleAlreadyRegistered.selector);

        vm.prank(owner);
        perpManager.registerLockupPeriodModule(lockup);
    }

    /* SQRT PRICE IMPACT LIMIT MODULE */

    function test_RegisterSqrtPriceImpactLimitModule() public {
        assert(!perpManager.isSqrtPriceImpactLimitRegistered(sqrtPriceImpactLimit));

        vm.prank(owner);
        perpManager.registerSqrtPriceImpactLimitModule(sqrtPriceImpactLimit);

        assert(perpManager.isSqrtPriceImpactLimitRegistered(sqrtPriceImpactLimit));
    }

    function test_RegisterSqrtPriceImpactLimitModule_Reverts_Unauthorized() public {
        address caller = vm.randomAddress();
        vm.assume(caller != owner);

        vm.expectRevert(Ownable.Unauthorized.selector);

        vm.prank(caller);
        perpManager.registerSqrtPriceImpactLimitModule(sqrtPriceImpactLimit);
    }

    function test_RegisterSqrtPriceImpactLimitModule_Reverts_ModuleAlreadyRegistered() public {
        vm.prank(owner);
        perpManager.registerSqrtPriceImpactLimitModule(sqrtPriceImpactLimit);

        vm.expectRevert(IPerpManager.ModuleAlreadyRegistered.selector);

        vm.prank(owner);
        perpManager.registerSqrtPriceImpactLimitModule(sqrtPriceImpactLimit);
    }
}
