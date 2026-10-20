// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../Base.sol";
import {IPerpGuardHook} from "src/interfaces/IPerpGuardHook.sol";
import {POOL_MANAGER, TICK_SPACING, MIN_SWAP_SQRT_PRICE} from "src/libraries/Constants.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

/// @dev Any V4 caller that is not the pool's registered Perp: every mutation it attempts must be rejected by
/// the guard hook, so pool liquidity and price can only change through a Perp path that updates the
/// capacity ledgers.
import {PerpGuardHook} from "src/PerpGuardHook.sol";

contract PoolIntruder is IUnlockCallback {
    uint8 internal constant ADD_LIQUIDITY = 0;
    uint8 internal constant REMOVE_LIQUIDITY = 1;
    uint8 internal constant SWAP = 2;
    PoolKey internal key;

    constructor(PoolKey memory key_) {
        key = key_;
    }

    function attack(uint8 action) external {
        POOL_MANAGER.unlock(abi.encode(action));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        uint8 action = abi.decode(data, (uint8));
        if (action == ADD_LIQUIDITY) {
            POOL_MANAGER.modifyLiquidity(key, ModifyLiquidityParams(-TICK_SPACING, TICK_SPACING, 1e6, 0), "");
        } else if (action == REMOVE_LIQUIDITY) {
            POOL_MANAGER.modifyLiquidity(key, ModifyLiquidityParams(-TICK_SPACING, TICK_SPACING, -1, 0), "");
        } else if (action == SWAP) {
            POOL_MANAGER.swap(key, SwapParams(true, -1, MIN_SWAP_SQRT_PRICE), "");
        } else {
            POOL_MANAGER.donate(key, 1, 1, "");
        }
        return "";
    }
}

contract PerpGuardHookTest is Base {
    uint8 internal constant ADD_LIQUIDITY = 0;
    uint8 internal constant REMOVE_LIQUIDITY = 1;
    uint8 internal constant SWAP = 2;
    uint8 internal constant DONATE = 3;

    PoolIntruder internal intruder;

    function setUp() public override {
        super.setUp();
        intruder = new PoolIntruder(perp.poolKey());
    }

    /// @dev The hook's revert reaches the caller wrapped in V4's ERC-7751 `WrappedError`.
    function expectUnauthorized(bytes4 hookSelector) internal {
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

    function test_directAddLiquidity_Reverts_UnauthorizedPoolAction() public {
        expectUnauthorized(IHooks.beforeAddLiquidity.selector);
        intruder.attack(ADD_LIQUIDITY);
    }

    function test_directRemoveLiquidity_Reverts_UnauthorizedPoolAction() public {
        expectUnauthorized(IHooks.beforeRemoveLiquidity.selector);
        intruder.attack(REMOVE_LIQUIDITY);
    }

    function test_directSwap_Reverts_UnauthorizedPoolAction() public {
        expectUnauthorized(IHooks.beforeSwap.selector);
        intruder.attack(SWAP);
    }

    function test_directDonate_Reverts_UnauthorizedPoolAction() public {
        expectUnauthorized(IHooks.beforeDonate.selector);
        intruder.attack(DONATE);
    }

    function test_initializeWithHook_Reverts_NonFactory() public {
        PoolKey memory key = perp.poolKey();
        key.tickSpacing = TICK_SPACING * 2; // fresh pool id on the same hook
        expectUnauthorized(IHooks.beforeInitialize.selector);
        POOL_MANAGER.initialize(key, TickMath.getSqrtPriceAtTick(0));
    }

    function test_registerPerp_Reverts_NonFactory() public {
        PoolKey memory key = perp.poolKey();
        key.tickSpacing *= 2;
        vm.expectRevert(IPerpGuardHook.UnauthorizedPoolAction.selector);
        vm.prank(users.attacker);
        PerpGuardHook(TEST_PERP_GUARD_HOOK).registerPerp(key, address(perp));
        assertEq(PerpGuardHook(TEST_PERP_GUARD_HOOK).perps(key.toId()), address(0));
    }

    function test_registerPerp_Reverts_AlreadyRegistered() public {
        PoolKey memory key = perp.poolKey();
        vm.expectRevert(IPerpGuardHook.UnauthorizedPoolAction.selector);
        vm.prank(address(perpFactory));
        PerpGuardHook(TEST_PERP_GUARD_HOOK).registerPerp(key, users.attacker);
        assertEq(PerpGuardHook(TEST_PERP_GUARD_HOOK).perps(key.toId()), address(perp));
    }

    function test_registerPerp_Reverts_ZeroPerp() public {
        PoolKey memory key = perp.poolKey();
        key.tickSpacing *= 2;
        vm.expectRevert(IPerpGuardHook.UnauthorizedPoolAction.selector);
        vm.prank(address(perpFactory));
        PerpGuardHook(TEST_PERP_GUARD_HOOK).registerPerp(key, address(0));
        assertEq(PerpGuardHook(TEST_PERP_GUARD_HOOK).perps(key.toId()), address(0));
    }
}
