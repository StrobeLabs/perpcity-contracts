// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

/// @title IAccountingToken
/// @notice Initializes valueless pool currencies whose balances remain in the PoolManager.
interface IAccountingToken {
    /// @notice Mints the full accounting-token supply to the PoolManager and matching ERC-6909 claims to `perp`.
    /// @dev Emits the ERC-20 mint event. Must be called once, during a PoolManager unlock; later token transfers
    /// revert.
    ///
    /// @param perp The market receiving the ERC-6909 claims.
    function initialize(address perp) external;
}
