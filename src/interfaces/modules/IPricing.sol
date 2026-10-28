// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

/// @title IPricing
/// @notice Defines the mark price used for position valuation and risk checks.
interface IPricing {
    /// @notice Returns the mark price used for PnL, position value, and risk checks.
    /// @dev Inputs and output are scaled by 2^96. The module is trusted to return a valid nonzero price; AMM
    /// execution uses the pool price separately.
    /// Production pricing uses the bounded AMM/index EMA spread, not the live AMM price, so a swap alone cannot
    /// immediately move the mark and reprice PnL, health, or liquidation eligibility.
    ///
    /// @param ammPrice The current AMM price.
    /// @param index The current index.
    /// @param emaAmmPrice The AMM-price EMA.
    /// @param emaIndex The index EMA.
    /// @return The mark price, scaled by 2^96.
    function fairPrice(
        uint256 ammPrice,
        uint256 index,
        uint256 emaAmmPrice,
        uint256 emaIndex
    )
        external
        view
        returns (uint256);
}
