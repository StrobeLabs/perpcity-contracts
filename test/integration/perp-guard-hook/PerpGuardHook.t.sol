// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { IHooks } from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import { CustomRevert } from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import { Hooks } from "@uniswap/v4-core/src/libraries/Hooks.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { IPerpGuardHook } from "src/interfaces/IPerpGuardHook.sol";
import { POOL_MANAGER, TICK_SPACING } from "src/libraries/Constants.sol";

import { Base } from "../../Base.sol";
import { PoolAction, PoolIntruder } from "../../mocks/PoolIntruder.sol";

contract PerpGuardHookIntegrationTest is Base {
    PoolIntruder internal intruder;

    function setUp() public override {
        super.setUp();
        intruder = new PoolIntruder(perp.poolKey());
    }

    function test_directAddLiquidity_Reverts_UnauthorizedPoolAction() public {
        _expectRevert_UnauthorizedPoolAction(IHooks.beforeAddLiquidity.selector);
        vm.prank(users.attacker);
        intruder.attack(PoolAction.AddLiquidity);
    }

    function test_directRemoveLiquidity_Reverts_UnauthorizedPoolAction() public {
        _expectRevert_UnauthorizedPoolAction(IHooks.beforeRemoveLiquidity.selector);
        vm.prank(users.attacker);
        intruder.attack(PoolAction.RemoveLiquidity);
    }

    function test_directSwap_Reverts_UnauthorizedPoolAction() public {
        _expectRevert_UnauthorizedPoolAction(IHooks.beforeSwap.selector);
        vm.prank(users.attacker);
        intruder.attack(PoolAction.Swap);
    }

    function test_directDonate_Reverts_UnauthorizedPoolAction() public {
        _expectRevert_UnauthorizedPoolAction(IHooks.beforeDonate.selector);
        vm.prank(users.attacker);
        intruder.attack(PoolAction.Donate);
    }

    function test_initializeWithHook_Reverts_NonFactory() public {
        PoolKey memory key = perp.poolKey();
        key.tickSpacing = TICK_SPACING * 2; // fresh pool id on the same hook
        _expectRevert_UnauthorizedPoolAction(IHooks.beforeInitialize.selector);
        vm.prank(users.attacker);
        POOL_MANAGER.initialize(key, TickMath.getSqrtPriceAtTick(0));
    }

    /// @dev The hook's revert reaches the caller wrapped in V4's ERC-7751 `WrappedError`.
    function _expectRevert_UnauthorizedPoolAction(bytes4 hookSelector) internal {
        vm.expectRevert(
            abi.encodeWithSelector(
                CustomRevert.WrappedError.selector,
                TEST_PERP_GUARD_HOOK,
                hookSelector,
                abi.encodeWithSelector(IPerpGuardHook.UnauthorizedPoolAction.selector),
                abi.encodeWithSelector(Hooks.HookCallFailed.selector)
            )
        );
    }
}
