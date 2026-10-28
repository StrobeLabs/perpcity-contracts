// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

/// @title IPriceImpact
/// @notice Defines the price band used to limit swap execution.
interface IPriceImpact {
    /// @notice Returns the minimum and maximum square root prices permitted for swap execution.
    /// @dev All prices are scaled by 2^96. The core relaxes any bound that excludes the pre-swap price to permit
    /// convergence, and clamps swap limits to the global pool domain.
    ///
    /// Notes:
    /// - Bounds should satisfy `sqrtMin <= sqrtMax`.
    /// - Anchor production bounds to the mark; following the live AMM price or its EMA allows repeated outward
    /// moves.
    /// - With mark-relative bounds, a mark jump can permit a single corrective swap across the gap to the new
    /// band; the configured percentage does not cap movement from the starting AMM price.
    /// - Inside the production modules' strict band, ignoring integer rounding, premium bound m and impact bound b
    /// allow AMM/index ratios from `(1 - m) * (1 - b)` to `(1 + m) * (1 + b)`. Choose both bounds together.
    ///
    /// @param ammPrice The current AMM price.
    /// @param index The current index.
    /// @param emaAmmPrice The AMM-price EMA.
    /// @param emaIndex The index EMA.
    /// @param markPrice The pricing module's current mark price.
    /// @return sqrtMin The minimum square root price.
    /// @return sqrtMax The maximum square root price.
    function sqrtPriceBounds(
        uint256 ammPrice,
        uint256 index,
        uint256 emaAmmPrice,
        uint256 emaIndex,
        uint256 markPrice
    )
        external
        view
        returns (uint256 sqrtMin, uint256 sqrtMax);
}
