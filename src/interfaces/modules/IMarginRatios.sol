// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

/// @title IMarginRatios
/// @notice Interface that a margin ratios module must implement.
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
