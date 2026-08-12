// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {IPerpGuardHook} from "./interfaces/IPerpGuardHook.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";

/// @dev OVERVIEW
/// This contract is a Uniswap V4 hook that restricts pool actions to the Perp contract associated with the pool. A
/// single hook instance is shared across all perp pools.
///
/// @dev SECURITY MODEL
/// This hook only gates Uniswap V4 pool mutations by checking that the PoolManager sender is the registered Perp for
/// the pool. It does not validate position health, accounting correctness, pricing, or module behavior.

contract PerpGuardHook is IPerpGuardHook {
    address public immutable PERP_FACTORY;
    mapping(PoolId poolId => address perp) public perps;

    constructor(address factory) {
        PERP_FACTORY = factory;
    }

    /// @notice Restricts Uniswap V4 pool initialization for perp-hooked pools to the perp factory.
    /// @dev Without this gate, anyone can pre-initialize a pool at the deterministically-predictable `PoolKey`
    /// (derived from the caller and salt of a pending `createPerp` transaction) and permanently brick that
    /// (creator, salt) market: the factory's later `POOL_MANAGER.initialize` reverts `PoolAlreadyInitialized`
    /// (rd1-M-12). The PoolManager only invokes this callback because the hook address carries the
    /// `BEFORE_INITIALIZE_FLAG` bit, and `msg.sender` here is whoever called `POOL_MANAGER.initialize`.
    function beforeInitialize(address sender, PoolKey calldata, uint160) external view returns (bytes4) {
        if (sender != PERP_FACTORY) revert UnauthorizedPoolAction();
        return IHooks.beforeInitialize.selector;
    }

    function registerPerp(PoolKey calldata key, address perp) external {
        if (msg.sender != PERP_FACTORY) revert UnauthorizedPoolAction();

        PoolId poolId = key.toId();
        if (perps[poolId] != address(0)) revert UnauthorizedPoolAction();
        if (perp == address(0)) revert UnauthorizedPoolAction();

        perps[poolId] = perp;
    }

    function beforeAddLiquidity(address sender, PoolKey calldata key, ModifyLiquidityParams calldata, bytes calldata)
        external
        view
        returns (bytes4)
    {
        _checkAuthorized(sender, key);
        return IHooks.beforeAddLiquidity.selector;
    }

    function beforeRemoveLiquidity(address sender, PoolKey calldata key, ModifyLiquidityParams calldata, bytes calldata)
        external
        view
        returns (bytes4)
    {
        _checkAuthorized(sender, key);
        return IHooks.beforeRemoveLiquidity.selector;
    }

    function beforeSwap(address sender, PoolKey calldata key, SwapParams calldata, bytes calldata)
        external
        view
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        _checkAuthorized(sender, key);
        return (IHooks.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
    }

    function beforeDonate(address sender, PoolKey calldata key, uint256, uint256, bytes calldata)
        external
        view
        returns (bytes4)
    {
        _checkAuthorized(sender, key);
        return IHooks.beforeDonate.selector;
    }

    function _checkAuthorized(address sender, PoolKey calldata key) internal view {
        if (sender != perps[key.toId()]) revert UnauthorizedPoolAction();
    }
}
