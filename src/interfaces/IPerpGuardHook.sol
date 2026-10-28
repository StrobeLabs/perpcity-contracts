// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";

/// @title IPerpGuardHook
/// @notice Registers the Perp authorized to mutate each market pool.
interface IPerpGuardHook {
    /// @notice Thrown when registration is invalid or a pool action has an unauthorized sender.
    error UnauthorizedPoolAction();

    /// @notice Registers the Perp authorized to mutate a pool.
    /// @dev Reverts with `UnauthorizedPoolAction` if registration is invalid. The hook gates pool mutations, not
    /// position health or module behavior.
    ///
    /// Requirements:
    /// - The caller must be the configured factory.
    /// - The pool must not already be registered, and `perp` must be nonzero.
    ///
    /// @param key The market's pool key.
    /// @param perp The Perp authorized to mutate the pool.
    function registerPerp(PoolKey calldata key, address perp) external;
}
