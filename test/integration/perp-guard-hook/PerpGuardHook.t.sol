// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {TransientStateLibrary} from "@uniswap/v4-core/src/libraries/TransientStateLibrary.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IPerpGuardHook} from "src/interfaces/IPerpGuardHook.sol";
import {POOL_MANAGER, TICK_SPACING} from "src/libraries/Constants.sol";
import {PerpGuardHook} from "src/PerpGuardHook.sol";

import {Base} from "../../Base.sol";
import {PoolAction, PoolIntruder} from "../../mocks/PoolIntruder.sol";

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

    function test_unregisteredPool_RejectsEveryMutationAndRelocks() public {
        PoolKey memory key = perp.poolKey();
        key.tickSpacing *= 2;
        uint160 sqrtPrice = TickMath.getSqrtPriceAtTick(0);
        vm.prank(address(perpFactory));
        POOL_MANAGER.initialize(key, sqrtPrice);
        PoolIntruder unregistered = new PoolIntruder(key);
        vm.label(address(unregistered), "UnregisteredPoolCaller");
        bytes4[4] memory selectors = [
            IHooks.beforeAddLiquidity.selector,
            IHooks.beforeRemoveLiquidity.selector,
            IHooks.beforeSwap.selector,
            IHooks.beforeDonate.selector
        ];
        for (uint256 i; i < selectors.length; ++i) {
            _expectRevert_UnauthorizedPoolAction(selectors[i]);
            unregistered.attack(PoolAction(i));
            assertEq(PerpGuardHook(TEST_PERP_GUARD_HOOK).perps(key.toId()), address(0));
            assertEq(PerpGuardHook(TEST_PERP_GUARD_HOOK).perps(perp.poolId()), address(perp));
            assertEq(StateLibrary.getLiquidity(POOL_MANAGER, key.toId()), 0);
            (uint160 currentPrice,,,) = StateLibrary.getSlot0(POOL_MANAGER, key.toId());
            assertEq(currentPrice, sqrtPrice);
            assertEq(TransientStateLibrary.getNonzeroDeltaCount(POOL_MANAGER), 0);
            assertFalse(TransientStateLibrary.isUnlocked(POOL_MANAGER));
        }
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
