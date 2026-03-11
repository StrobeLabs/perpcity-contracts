// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

/// @title IPricing
/// @notice Interface that a pricing module must implement.
interface IPricing {
    /// @notice Returns the fair price of a perp.
    /// @dev All prices are scaled by 2^96.
    /// @param mark The current mark price.
    /// @param index The current index price.
    /// @param emaMark The current mark EMA.
    /// @param emaIndex The current index EMA.
    /// @return fairPrice The fair price of the perp.
    function fairPrice(uint256 mark, uint256 index, uint256 emaMark, uint256 emaIndex) external view returns (uint256);
}