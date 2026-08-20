// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

/// @dev OVERVIEW
/// This is the interface that PriceImpact modules must implement. This module defines how price impact is controlled.
/// Since perps use Uniswap V4 AMMs, prices can be manipulated. This module defines the amount the price can move in any
/// given action.
///
/// @dev GUIDELINES
/// The price impact module should provide manipulation resistance. For example, it may be tied to an EMA price such
/// that price movements are slowed down. Returned bounds should satisfy sqrtMin <= sqrtMax.

interface IPriceImpact {
    /// @notice Thrown when the configured price impact bound exceeds MAX_PRICE_IMPACT_BOUND.
    error PriceImpactBoundTooHigh();

    /// @notice Emitted when the price impact bound is set.
    event PriceImpactBoundSet(uint256 priceImpactBound);

    /// @notice Returns the maximum accepted price impact bound, equal to 100%.
    function MAX_PRICE_IMPACT_BOUND() external view returns (uint256);

    /// @notice Returns the symmetric price impact bound, WAD-scaled.
    function priceImpactBound() external view returns (uint256);

    /// @notice Returns the minimum and maximum sqrt price bounds for a perp.
    /// @dev All prices are scaled by 2^96.
    /// @param ammPrice The current amm price.
    /// @param index The current index price.
    /// @param emaAmmPrice The current amm price EMA.
    /// @param emaIndex The current index EMA.
    /// @return sqrtMin The minimum sqrt price bound.
    /// @return sqrtMax The maximum sqrt price bound.
    function sqrtPriceBounds(uint256 ammPrice, uint256 index, uint256 emaAmmPrice, uint256 emaIndex)
        external
        view
        returns (uint256 sqrtMin, uint256 sqrtMax);
}
