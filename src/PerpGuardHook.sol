// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

import {IPerpGuardHook} from "./interfaces/IPerpGuardHook.sol";

/// @title PerpGuardHook
/// @notice See the documentation in {IPerpGuardHook}.
contract PerpGuardHook is IPerpGuardHook {
    /// @notice The factory authorized to initialize pools and register their Perp contracts.
    address public immutable PERP_FACTORY;
    /// @notice The Perp authorized to mutate each registered pool; zero means unregistered.
    mapping(PoolId poolId => address perp) public perps;

    /*//////////////////////////////////////////////////////////////////////////
                                    CONSTRUCTOR
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Binds the hook to its registering factory and validates its hook-permission address bits.
    /// @param factory The factory allowed to initialize pools and register their Perp contracts.
    constructor(address factory) {
        PERP_FACTORY = factory;
        Hooks.validateHookPermissions(
            IHooks(address(this)),
            Hooks.Permissions({
                beforeInitialize: true,
                afterInitialize: false,
                beforeAddLiquidity: true,
                afterAddLiquidity: false,
                beforeRemoveLiquidity: true,
                afterRemoveLiquidity: false,
                beforeSwap: true,
                afterSwap: false,
                beforeDonate: true,
                afterDonate: false,
                beforeSwapReturnDelta: false,
                afterSwapReturnDelta: false,
                afterAddLiquidityReturnDelta: false,
                afterRemoveLiquidityReturnDelta: false
            })
        );
    }

    /*//////////////////////////////////////////////////////////////////////////
                                    REGISTRATION
    //////////////////////////////////////////////////////////////////////////*/

    /// @inheritdoc IPerpGuardHook
    function registerPerp(PoolKey calldata key, address perp) external override {
        require(msg.sender == PERP_FACTORY, UnauthorizedPoolAction());

        PoolId poolId = key.toId();
        require(perps[poolId] == address(0), UnauthorizedPoolAction());
        require(perp != address(0), UnauthorizedPoolAction());

        perps[poolId] = perp;
    }

    /*//////////////////////////////////////////////////////////////////////////
                                  UNISWAP V4 HOOKS
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Allows the factory to initialize a market pool.
    /// @dev Reverts with `UnauthorizedPoolAction` unless `sender` is the configured factory.
    /// @param sender The caller that requested pool initialization.
    /// @return The selector acknowledging the initialization hook.
    function beforeInitialize(address sender, PoolKey calldata, uint160) external view returns (bytes4) {
        require(sender == PERP_FACTORY, UnauthorizedPoolAction());
        return IHooks.beforeInitialize.selector;
    }

    /// @notice Restricts liquidity additions to the pool's registered Perp.
    /// @dev Reverts with `UnauthorizedPoolAction` for any other `sender`.
    /// @param sender The caller that requested the pool operation.
    /// @param key The pool key used to look up the registered Perp.
    /// @return The selector acknowledging the hook.
    function beforeAddLiquidity(address sender, PoolKey calldata key, ModifyLiquidityParams calldata, bytes calldata)
        external
        view
        returns (bytes4)
    {
        _checkAuthorized(sender, key);
        return IHooks.beforeAddLiquidity.selector;
    }

    /// @notice Restricts liquidity removals to the pool's registered Perp.
    /// @dev Reverts with `UnauthorizedPoolAction` for any other `sender`.
    /// @param sender The caller that requested the pool operation.
    /// @param key The pool key used to look up the registered Perp.
    /// @return The selector acknowledging the hook.
    function beforeRemoveLiquidity(address sender, PoolKey calldata key, ModifyLiquidityParams calldata, bytes calldata)
        external
        view
        returns (bytes4)
    {
        _checkAuthorized(sender, key);
        return IHooks.beforeRemoveLiquidity.selector;
    }

    /// @notice Restricts swaps to the pool's registered Perp.
    /// @dev Reverts with `UnauthorizedPoolAction` for any other `sender`.
    /// @param sender The caller that requested the pool operation.
    /// @param key The pool key used to look up the registered Perp.
    /// @return The selector acknowledging the hook.
    /// @return Zero custom accounting delta.
    /// @return Zero LP-fee override.
    function beforeSwap(address sender, PoolKey calldata key, SwapParams calldata, bytes calldata)
        external
        view
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        _checkAuthorized(sender, key);
        return (IHooks.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
    }

    /// @notice Restricts pool donations to the pool's registered Perp.
    /// @dev Reverts with `UnauthorizedPoolAction` for any other `sender`.
    /// @param sender The caller that requested the pool operation.
    /// @param key The pool key used to look up the registered Perp.
    /// @return The selector acknowledging the hook.
    function beforeDonate(address sender, PoolKey calldata key, uint256, uint256, bytes calldata)
        external
        view
        returns (bytes4)
    {
        _checkAuthorized(sender, key);
        return IHooks.beforeDonate.selector;
    }

    /*//////////////////////////////////////////////////////////////////////////
                                      INTERNAL
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Requires `sender` to be the Perp registered for `key`.
    /// @param sender The caller that requested the pool operation.
    /// @param key The pool key used to look up the registered Perp.
    function _checkAuthorized(address sender, PoolKey calldata key) internal view {
        require(sender == perps[key.toId()], UnauthorizedPoolAction());
    }
}
