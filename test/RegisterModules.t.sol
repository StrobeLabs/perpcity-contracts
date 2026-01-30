// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {PerpManagerTestBase} from "./base/PerpManagerTestBase.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";

contract RegisterModulesTest is PerpManagerTestBase {
    function test_RegisterFeesModule() public {
        assert(!perpManager.isFeesRegistered(fees));

        vm.prank(owner);
        perpManager.registerFeesModule(fees);

        assert(perpManager.isFeesRegistered(fees));
    }

    function testFuzz_RegisterFeesModule_Reverts_Unauthorized(
        address caller
    ) public {
        vm.assume(caller != owner);

        vm.expectRevert(Ownable.Unauthorized.selector);

        vm.prank(caller);
        perpManager.registerFeesModule(fees);
    }

    function test_RegisterMarginRatiosModule() public {
        assert(!perpManager.isMarginRatiosRegistered(marginRatios));

        vm.prank(owner);
        perpManager.registerMarginRatiosModule(marginRatios);

        assert(perpManager.isMarginRatiosRegistered(marginRatios));
    }

    function testFuzz_RegisterMarginRatiosModule_Reverts_Unauthorized(
        address caller
    ) public {
        vm.assume(caller != owner);

        vm.expectRevert(Ownable.Unauthorized.selector);

        vm.prank(caller);
        perpManager.registerMarginRatiosModule(marginRatios);
    }

    function test_RegisterLockupPeriodModule() public {
        assert(!perpManager.isLockupPeriodRegistered(lockup));

        vm.prank(owner);
        perpManager.registerLockupPeriodModule(lockup);

        assert(perpManager.isLockupPeriodRegistered(lockup));
    }

    function testFuzz_RegisterLockupPeriodModule_Reverts_Unauthorized(
        address caller
    ) public {
        vm.assume(caller != owner);

        vm.expectRevert(Ownable.Unauthorized.selector);

        vm.prank(caller);
        perpManager.registerLockupPeriodModule(lockup);
    }

    function test_RegisterSqrtPriceImpactLimitModule() public {
        assert(
            !perpManager.isSqrtPriceImpactLimitRegistered(sqrtPriceImpactLimit)
        );

        vm.prank(owner);
        perpManager.registerSqrtPriceImpactLimitModule(sqrtPriceImpactLimit);

        assert(
            perpManager.isSqrtPriceImpactLimitRegistered(sqrtPriceImpactLimit)
        );
    }

    function testFuzz_RegisterSqrtPriceImpactLimitModule_Reverts_Unauthorized(
        address caller
    ) public {
        vm.assume(caller != owner);

        vm.expectRevert(Ownable.Unauthorized.selector);

        vm.prank(caller);
        perpManager.registerSqrtPriceImpactLimitModule(sqrtPriceImpactLimit);
    }
}
