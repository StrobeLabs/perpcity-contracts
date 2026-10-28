// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { IPerpGuardHook } from "src/interfaces/IPerpGuardHook.sol";
import { PerpGuardHook } from "src/PerpGuardHook.sol";

import { Base } from "../../Base.sol";

contract PerpGuardHookTest is Base {
    function test_registerPerp_Reverts_NonFactory() public {
        PoolKey memory key = perp.poolKey();
        key.tickSpacing *= 2;
        vm.expectRevert(IPerpGuardHook.UnauthorizedPoolAction.selector);
        vm.prank(users.attacker);
        PerpGuardHook(TEST_PERP_GUARD_HOOK).registerPerp(key, address(perp));
    }

    function test_registerPerp_Reverts_AlreadyRegistered() public {
        PoolKey memory key = perp.poolKey();
        vm.expectRevert(IPerpGuardHook.UnauthorizedPoolAction.selector);
        vm.prank(address(perpFactory));
        PerpGuardHook(TEST_PERP_GUARD_HOOK).registerPerp(key, users.attacker);
    }

    function test_registerPerp_Reverts_ZeroPerp() public {
        PoolKey memory key = perp.poolKey();
        key.tickSpacing *= 2;
        vm.expectRevert(IPerpGuardHook.UnauthorizedPoolAction.selector);
        vm.prank(address(perpFactory));
        PerpGuardHook(TEST_PERP_GUARD_HOOK).registerPerp(key, address(0));
    }
}
