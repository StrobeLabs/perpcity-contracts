// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

/// @title IPerpGuardHook
/// @notice Interface for the PerpGuardHook contract.
interface IPerpGuardHook {
    /// @notice Thrown when a pool action is attempted by any caller other than the Perp contract.
    error UnauthorizedPoolAction();

    /// @notice Registers a perp in the guard hook.
    /// @param key The pool key of the perp.
    /// @param perp The address of the perp.
    function registerPerp(PoolKey calldata key, address perp) external;
}
