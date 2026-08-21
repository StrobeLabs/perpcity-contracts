// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

/// @dev OVERVIEW
/// This is the interface that PriceImpact modules must implement. This module defines the band the post-swap amm
/// price must land in.
///
/// @dev GUIDELINES
/// Anchor the band to the mark, never to the live amm price or its EMA. An anchor that follows the amm lets a trader
/// push the price to the edge, wait for the anchor to follow, and repeat. Bounds should satisfy sqrtMin <= sqrtMax.
///
/// PerpAmmLogic relaxes whichever side excludes the pre-swap price, so the amm can always move toward the mark and
/// never away from it. A module therefore cannot block a corrective swap or halt the market.
///
/// The bound composes with the pricing module's premium bound m: the amm diverges from the index by at most
/// (1 + m) * (1 + bound) above and (1 - m) * (1 - bound) below. Pick the pair together.

interface IPriceImpact {
    /// @notice Returns the minimum and maximum sqrt price bounds for a perp.
    /// @dev All prices are scaled by 2^96.
    /// @param ammPrice The current amm price.
    /// @param index The current index price.
    /// @param emaAmmPrice The current amm price EMA.
    /// @param emaIndex The current index EMA.
    /// @param markPrice The current mark price produced by the pricing module.
    /// @return sqrtMin The minimum sqrt price bound.
    /// @return sqrtMax The maximum sqrt price bound.
    function sqrtPriceBounds(uint256 ammPrice, uint256 index, uint256 emaAmmPrice, uint256 emaIndex, uint256 markPrice)
        external
        view
        returns (uint256 sqrtMin, uint256 sqrtMax);
}
