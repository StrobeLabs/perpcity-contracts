// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

/// @title IBatch
/// @notice Executes multiple calls to this contract in a single transaction.
interface IBatch {
    /// @notice Delegatecalls this contract with each of `calls` in order, so every call runs with the original
    /// `msg.sender` and its own access checks. Reverts with the revert data of the first failing call.
    /// @param calls The ABI-encoded calls to this contract.
    /// @return results The return data of each call, empty for calls that return nothing.
    function batch(bytes[] calldata calls) external returns (bytes[] memory results);
}
