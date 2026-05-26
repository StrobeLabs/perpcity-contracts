// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

/// @dev OVERVIEW
/// This is the interface that Fees modules must implement.
///
/// @dev SWAP FEES
/// These fees are charged to takers on any swap as a percentage of the swapped value. Their sum must be less than or
/// equal to 1e6 (100%).
/// * cFee: The fee reserved for the market creator to collect.
/// * insFee: The fee sent into the insurance fund.
/// * lpFee: The fee paid to liquidity providers.
///
/// @dev UTILIZATION FEES
/// This fee is paid from takers to makers over time based on the percentage of available capacity used. The long and
/// short fees must both be less than or equal to 1e18 (100%). It is recommended that the utilization fee curve
/// incentivizes an optimal utilization rate such that liquidity is not idle but taker open interest does not exceed
/// capacity.
/// * longFee: The utilization fee for long positions.
/// * shortFee: The utilization fee for short positions.
///
/// @dev LIQUIDATION FEES
/// This fee is charged to takers and makers on any liquidation. It contributes to liquidation eligibility. The fee must
/// be less than or equal to 1e6 (100%).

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
