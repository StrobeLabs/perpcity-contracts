// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

/// @dev OVERVIEW
/// This is the interface that MarginRatios modules must implement.
///
/// @dev MARGIN RATIOS
/// Margin ratios are the risk thresholds that positions are checked against at various stages of their lifecycle. They
/// are all denominated in 1e6 and are applied to position equity divided by position value.
/// * init: The minimum initial margin ratio.
/// * liq: The margin ratio at which the position is liquidatable.
/// * backstop: The margin ratio at which the position can be backstopped.
///
/// @dev LIVE SEMANTICS
/// Perp does not persist margin ratios on positions. Every gate — open, adjustment, maker-to-taker conversion,
/// liquidation eligibility, backstop eligibility and restoration, and previews — reads the applicable maker or taker
/// tuple from this module at the start of the action and uses that same tuple throughout. Ratio changes therefore
/// apply immediately to all outstanding positions in the market, not just to positions opened afterwards.
///
/// Because raising the liquidation or backstop threshold can make existing positions instantly eligible for
/// liquidation or seizure, implementations must not change their returned tuples immediately: updates must be
/// scheduled and only activate atomically after a nonzero delay, giving position holders time to add margin, reduce
/// exposure, or close (see MarginRatios for the reference schedule/execute/cancel flow). For the same reason,
/// swapping the module itself on a Perp must not bypass that delay: the market's governor must be a delayed
/// authority (a timelock) with a delay at least as long as the module's ratio-update delay before the market accepts
/// user positions. Perp cannot enforce this on-chain; it is an operational requirement on market governance.
///
/// @dev GUIDELINES
/// For both makers and takers, backstop < liq < init. It is recommended that maker ratios are set more conservatively
/// than taker ratios.
///
/// The taker liquidation ratio must budget for the costs a forced close realizes from position margin: liquidation
/// eligibility subtracts only the explicit (nominal) liquidation fee, while the close itself additionally charges swap
/// fees (LP + protocol + creator + insurance) on the closed volume and realizes slippage. The paid liquidation fee on
/// a partial is min(nominal, max(post-slice equity − worst-case remainder close, 0)). The close is the adverse edge
/// of the price-impact band, and the fee rate is the module maximum plus the protocol-fee cap. A full close reserves
/// nothing. The paid fee cannot itself consume insurance or mint bad debt. Partial health improvement scores
/// the equity-capped nominal fee, so a reserve-zeroed payout does not waive the freeze when equity still covers
/// that fee. Set the ratio comfortably above the market's total swap-fee rate plus a slippage
/// allowance; a ratio at or below those closing costs still lets boundary liquidations realize bad debt.
///
/// Maker removals can pay little or no fee when residual exposure dominates. Size maker and taker liquidation ratios
/// so the converted residual stays economical to liquidate: every maker liquidation step caps its fee at the equity
/// above the residual's taker liquidation buffer (taker liq times the residual a full removal would leave at mark; a
/// partial removal at the same price does not change that residual; a full liquidity removal that converts to a taker
/// keeps a non-zero buffer) and pays nothing inside it. A maker liquidation ratio at or above the taker one keeps that
/// cap from binding at the maker threshold.

interface IMarginRatios {
    /// @notice Returns the margin ratios maker positions are checked against.
    /// @dev All margin ratios are scaled by 1e6.
    /// @return init The minimum initial margin ratio.
    /// @return liq The margin ratio at which the position is liquidatable.
    /// @return backstop The margin ratio below which the position can be backstopped.
    function makerMarginRatios() external view returns (uint24 init, uint24 liq, uint24 backstop);

    /// @notice Returns the margin ratios taker positions are checked against.
    /// @dev All margin ratios are scaled by 1e6.
    /// @return init The minimum initial margin ratio.
    /// @return liq The margin ratio at which the position is liquidatable.
    /// @return backstop The margin ratio below which the position can be backstopped.
    function takerMarginRatios() external view returns (uint24 init, uint24 liq, uint24 backstop);
}
