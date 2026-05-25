// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

/// @title IAccountingToken
/// @notice Interface for the AccountingToken contract.
interface IAccountingToken {
    /// @notice Initializes the accounting token.
    /// @param perp The address of the perp.
    function initialize(address perp) external;
}
