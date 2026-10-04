// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {PricePair} from "../../libraries/Structs.sol";

/// @dev OVERVIEW
/// This is the interface that Fees modules must implement.
///
/// @dev SWAP FEES
/// These fees are charged to takers on any swap as a percentage of the swapped value. Together with the independently
/// configured protocol fee, their sum must be less than or equal to 1e6 (100%). The module receives the active
/// liquidity for each filled swap segment and the pre-swap spot/EMA prices, so any of these fees may be dynamic
/// (e.g. decaying as liquidity grows or rising with volatility). Core swap execution enforces the aggregate bound
/// on each quoted segment. For fixed inputs, the fee tuple must remain stable throughout one swap.
/// * cFee: The fee reserved for the market creator to collect.
/// * insFee: The fee sent into the insurance fund.
/// * lpFee: The fee paid to liquidity providers.
///
/// @dev UTILIZATION FEES
/// This fee is paid from takers to makers over time based on the percentage of available capacity used. The long and
/// short fees must both be less than or equal to 1e18 (100%). It is recommended that the utilization fee curve
/// incentivizes an optimal utilization rate such that liquidity is not idle but taker open interest does not exceed
/// capacity. Perp supplies utilization as an E6 bucket floored from openInterest / capacity. The discarded fraction is
/// strictly less than one ppm, and positive utilization below one ppm is supplied as zero. Implementations must
/// evaluate the supplied bucket as-is rather than assuming it contains additional precision.
/// * longFee: The utilization fee for long positions.
/// * shortFee: The utilization fee for short positions.
///
/// @dev LIQUIDATION FEES
/// This fee is charged to takers and makers on any liquidation. It contributes to liquidation eligibility. The fee must
/// be less than or equal to 1e6 (100%).

interface IFees {
    /// @notice Returns the fees charged on taker volume.
    /// @dev All fees are scaled by 1e6.
    /// @param liquidity The pool's active liquidity for the segment being charged.
    /// @param spots The pre-swap spot amm price and index value, scaled by 2^96.
    /// @param emas The pre-swap EMA amm price and index value, scaled by 2^96.
    /// @return cFee The creator fee.
    /// @return insFee The insurance fee.
    /// @return lpFee The liquidity provider fee.
    function fees(uint128 liquidity, PricePair calldata spots, PricePair calldata emas)
        external
        view
        returns (uint24 cFee, uint24 insFee, uint24 lpFee);

    /// @notice Returns the fee to charge positions on liquidation, scaled by 1e6.
    function liqFee() external view returns (uint24);

    /// @notice The largest swap-fee rate this module can charge without a parameter change, scaled by 1e6.
    /// @dev Excludes the protocol fee. Callers that budget a later close add `MAX_PROTOCOL_FEE`.
    function maxSwapFee() external view returns (uint256 rateE6);

    /// @notice Returns the utilization fees charged to takers per day.
    /// @dev Inputs are utilization buckets floored to 1e6 precision; outputs are scaled by 1e18.
    /// @param longUtilization Floored long-side utilization, scaled by 1e6.
    /// @param shortUtilization Floored short-side utilization, scaled by 1e6.
    /// @return longFee The long-side utilization fee per day, scaled by 1e18.
    /// @return shortFee The short-side utilization fee per day, scaled by 1e18.
    function utilFees(uint256 longUtilization, uint256 shortUtilization)
        external
        view
        returns (uint64 longFee, uint64 shortFee);
}
