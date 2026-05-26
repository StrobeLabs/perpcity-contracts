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
/// @dev GUIDELINES
/// For both makers and takers, backstop < liq < init. It is recommended that maker ratios are set more conservatively
/// than taker ratios.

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
