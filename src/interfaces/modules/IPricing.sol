// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

/// @dev OVERVIEW
/// This is the interface that Pricing modules must implement. The fair price returned by this module is used as the
/// mark price for estimating unrealized PnL, position value, and liquidation eligibility.

interface IPricing {
    /// @notice Thrown when the configured maximum premium ratio is not strictly below 100%.
    error MaxPremiumRatioTooHigh();

    /// @notice Emitted when the maximum premium ratio is set.
    event MaxPremiumRatioSet(uint256 maxPremiumRatio);

    /// @notice Returns the maximum premium the mark price may carry over the index, WAD-scaled.
    /// @dev Bounds how far the fair price may diverge from the index. Zero pins the mark to the index.
    function maxPremiumRatio() external view returns (uint256);

    /// @notice Returns the fair price of a perp.
    /// @dev All input values are scaled by 2^96. The output price must also be a valid nonzero price scaled by 2^96.
    /// @param ammPrice The current amm price.
    /// @param index The current index value.
    /// @param emaAmmPrice The current amm price EMA.
    /// @param emaIndex The current index value EMA.
    /// @return fairPrice The fair price of the perp.
    function fairPrice(uint256 ammPrice, uint256 index, uint256 emaAmmPrice, uint256 emaIndex)
        external
        view
        returns (uint256);
}
