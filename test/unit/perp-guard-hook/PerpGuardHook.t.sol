// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {BeforeSwapDelta} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import {IPerpGuardHook} from "src/interfaces/IPerpGuardHook.sol";
import {POOL_MANAGER, USDC} from "src/libraries/Constants.sol";
import {PerpGuardHook} from "src/PerpGuardHook.sol";

import {Base} from "../../Base.sol";

contract PerpGuardHookTest is Base {
    using SafeTransferLib for address;

    function test_registerPerp_Reverts_NonFactory() public {
        PoolKey memory key = perp.poolKey();
        key.tickSpacing *= 2;
        vm.expectRevert(IPerpGuardHook.UnauthorizedPoolAction.selector);
        vm.prank(users.attacker);
        PerpGuardHook(TEST_PERP_GUARD_HOOK).registerPerp(key, address(perp));
        assertEq(PerpGuardHook(TEST_PERP_GUARD_HOOK).perps(key.toId()), address(0));
        assertEq(PerpGuardHook(TEST_PERP_GUARD_HOOK).perps(perp.poolId()), address(perp));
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

    function test_poolAuthorization_RequiresEveryKeyFieldAndOwnMarket() public {
        PerpGuardHook hook = PerpGuardHook(TEST_PERP_GUARD_HOOK);
        PoolKey memory original = perp.poolKey();
        PoolId originalId = original.toId();
        for (uint256 i; i < 5; ++i) {
            PoolKey memory altered = perp.poolKey();
            if (i == 0) altered.currency0 = Currency.wrap(users.attacker);
            else if (i == 1) altered.currency1 = Currency.wrap(users.attacker);
            else if (i == 2) altered.fee = 1;
            else if (i == 3) altered.tickSpacing *= 2;
            else altered.hooks = IHooks(users.attacker);
            _assertActionsRejected(hook, address(perp), altered);
            assertEq(hook.perps(altered.toId()), address(0));
        }

        address otherMarket = address(createPerp(modules));
        _assertActionsRejected(hook, otherMarket, original);
        assertEq(hook.perps(originalId), address(perp));
    }

    function test_authorizedCallbacks_ReturnCanonicalSelectorsAndPreserveAccounting() public {
        openMaker1();
        openTaker1();
        PerpGuardHook hook = PerpGuardHook(TEST_PERP_GUARD_HOOK);
        PoolKey memory key = perp.poolKey();
        uint160 expectedPermissions = Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG
            | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.BEFORE_DONATE_FLAG;
        assertEq(uint160(address(hook)) & Hooks.ALL_HOOK_MASK, expectedPermissions);
        bytes32 beforeState = _callbackState();
        ModifyLiquidityParams memory liquidity;
        SwapParams memory swap;
        assertEq(hook.beforeInitialize(address(perpFactory), key, 0), IHooks.beforeInitialize.selector);
        assertEq(hook.beforeAddLiquidity(address(perp), key, liquidity, ""), IHooks.beforeAddLiquidity.selector);
        assertEq(hook.beforeRemoveLiquidity(address(perp), key, liquidity, ""), IHooks.beforeRemoveLiquidity.selector);
        assertEq(hook.beforeDonate(address(perp), key, 1, 1, ""), IHooks.beforeDonate.selector);
        (bytes4 selector, BeforeSwapDelta delta, uint24 feeOverride) = hook.beforeSwap(address(perp), key, swap, "");
        assertEq(selector, IHooks.beforeSwap.selector);
        assertEq(BeforeSwapDelta.unwrap(delta), 0);
        assertEq(feeOverride, 0);
        assertEq(hook.perps(key.toId()), address(perp));
        assertEq(_callbackState(), beforeState);
    }

    function _callbackState() internal view returns (bytes32) {
        (int24 tick, uint160 sqrtPrice, uint256 price, uint128 liquidity) = perp.poolState();
        return keccak256(
            abi.encode(
                tick,
                sqrtPrice,
                price,
                liquidity,
                perp.solvencyState(),
                perp.feeFund(),
                perp.cumulatives(),
                perp.fundingState(),
                perp.positions(posIds.maker1),
                perp.positions(posIds.taker1),
                USDC.balanceOf(address(perp)),
                POOL_MANAGER.balanceOf(address(perp), uint160(Currency.unwrap(perp.currency0()))),
                POOL_MANAGER.balanceOf(address(perp), uint160(Currency.unwrap(perp.currency1()))),
                perp.currency0().balanceOf(address(POOL_MANAGER)),
                perp.currency1().balanceOf(address(POOL_MANAGER)),
                PerpGuardHook(TEST_PERP_GUARD_HOOK).perps(perp.poolId())
            )
        );
    }

    function _assertActionsRejected(PerpGuardHook hook, address sender, PoolKey memory key) internal {
        ModifyLiquidityParams memory liquidity;
        SwapParams memory swap;
        vm.expectRevert(IPerpGuardHook.UnauthorizedPoolAction.selector);
        hook.beforeAddLiquidity(sender, key, liquidity, "");
        vm.expectRevert(IPerpGuardHook.UnauthorizedPoolAction.selector);
        hook.beforeRemoveLiquidity(sender, key, liquidity, "");
        vm.expectRevert(IPerpGuardHook.UnauthorizedPoolAction.selector);
        hook.beforeSwap(sender, key, swap, "");
        vm.expectRevert(IPerpGuardHook.UnauthorizedPoolAction.selector);
        hook.beforeDonate(sender, key, 1, 1, "");
    }
}
