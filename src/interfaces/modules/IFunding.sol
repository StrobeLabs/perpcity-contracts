// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

/// @title IFunding
/// @notice Interface that a funding module must implement.
interface IFunding {
    /// @notice Returns the funding paid per day per unit of position size in USD.
    /// @return funding The funding paid.
    function funding(uint256 ammPrice, uint256 index, uint256 emaAmmPrice, uint256 emaIndex)
        external
        view
        returns (int96);
}
