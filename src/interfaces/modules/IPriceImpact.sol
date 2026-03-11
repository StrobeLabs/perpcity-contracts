// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

/// @title IPriceImpact
/// @notice Interface that a price impact module must implement.
interface IPriceImpact {
    /// @notice Returns the minimum and maximum sqrt price bounds for a perp.
    /// @dev All prices are scaled by 2^96.
    /// @param mark The current mark price.
    /// @param index The current index price.
    /// @param emaMark The current mark EMA.
    /// @param emaIndex The current index EMA.
    /// @return sqrtMin The minimum sqrt price bound.
    /// @return sqrtMax The maximum sqrt price bound.
    function sqrtPriceBounds(uint256 mark, uint256 index, uint256 emaMark, uint256 emaIndex) external view returns (uint256 sqrtMin, uint256 sqrtMax);
}
