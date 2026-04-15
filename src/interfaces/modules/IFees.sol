// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

/// @title IFees
/// @notice Interface that a fees module must implement.
interface IFees {
    /// @notice Returns the fees charged on taker volume.
    /// @dev All fees are scaled by 1e6.
    /// @return cFee The creator fee.
    /// @return insFee The insurance fee.
    /// @return lpFee The liquidity provider fee.
    function fees() external view returns (uint24 cFee, uint24 insFee, uint24 lpFee);

    /// @notice Returns the utilization fees charged to takers per day.
    /// @dev Inputs are scaled by 1e6, outputs are scaled by 1e18.
    function utilFees(uint256 longUtilization, uint256 shortUtilization)
        external
        view
        returns (uint64 longFee, uint64 shortFee);

    /// @notice Returns the fee to charge positions on liquidation.
    /// @dev The fee is scaled by 1e6.
    /// @return fee The liquidation fee.
    function liqFee() external view returns (uint24);
}
