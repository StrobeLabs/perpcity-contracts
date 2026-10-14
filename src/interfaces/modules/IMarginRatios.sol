// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

/// @title IMarginRatios
/// @notice Defines the live initial, liquidation, and backstop margin ratios for a market.
interface IMarginRatios {
    /// @notice Returns the live margin ratios for maker positions.
    /// @dev Each action reads its applicable tuple once; updates affect all outstanding positions. Initial-margin
    /// admission excludes positive unrealized PnL. Liquidation eligibility deducts the nominal fee, while backstop
    /// restoration uses full equity.
    ///
    /// Notes:
    /// - Use `backstop < liq < init`, with all ratios scaled by 1e6.
    /// - Ratio changes must be delayed; the market governor's delay must be at least the module's update delay. The
    /// core cannot enforce that operational requirement.
    /// - Size liquidation ratios to cover swap fees and slippage as well as the liquidation fee. Maker liquidations
    /// reserve the residual's taker liquidation buffer.
    ///
    /// @return init The minimum initial margin ratio.
    /// @return liq The liquidation margin ratio.
    /// @return backstop The backstop margin ratio.
    function makerMarginRatios() external view returns (uint24 init, uint24 liq, uint24 backstop);

    /// @notice Returns the live margin ratios for taker positions.
    /// @dev Each action reads its applicable tuple once; updates affect all outstanding positions. Initial-margin
    /// admission excludes positive unrealized PnL. Liquidation eligibility deducts the nominal fee, while backstop
    /// restoration uses full equity.
    ///
    /// Notes:
    /// - Use `backstop < liq < init`, with all ratios scaled by 1e6.
    /// - Ratio changes must be delayed; the market governor's delay must be at least the module's update delay. The
    /// core cannot enforce that operational requirement.
    /// - Size liquidation ratios to cover swap fees and slippage as well as the liquidation fee. Maker liquidations
    /// reserve the residual's taker liquidation buffer.
    ///
    /// @return init The minimum initial margin ratio.
    /// @return liq The liquidation margin ratio.
    /// @return backstop The backstop margin ratio.
    function takerMarginRatios() external view returns (uint24 init, uint24 liq, uint24 backstop);
}
