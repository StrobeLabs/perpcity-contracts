// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { PricePair } from "../../libraries/Structs.sol";

/// @title IFees
/// @notice Defines swap, liquidation, and daily utilization fees for a market.
interface IFees {
    /// @notice Returns the swap-volume fees charged to takers.
    /// @dev Quotes each filled segment using its active liquidity and a fixed pre-swap price snapshot. The returned
    /// tuple must be stable for fixed inputs during a swap. Core execution rejects a sum, including the cached
    /// protocol fee, above 1e6.
    ///
    /// @param liquidity The pool's active liquidity for the segment being charged.
    /// @param spots The pre-swap AMM price and index, scaled by 2^96.
    /// @param emas The pre-swap AMM-price and index EMAs, scaled by 2^96.
    /// @return cFee The creator fee, scaled by 1e6.
    /// @return insFee The insurance fee, scaled by 1e6.
    /// @return lpFee The liquidity-provider fee, scaled by 1e6.
    function fees(
        uint128 liquidity,
        PricePair calldata spots,
        PricePair calldata emas
    )
        external
        view
        returns (uint24 cFee, uint24 insFee, uint24 lpFee);

    /// @notice Returns the nominal liquidation fee rate for maker and taker positions.
    /// @dev The nominal fee affects eligibility; the paid fee is capped by available equity and any close reserve.
    /// @return The liquidation fee rate, scaled by 1e6.
    function liqFee() external view returns (uint24);

    /// @notice Returns the largest aggregate swap-fee rate this module can charge without a parameter change.
    /// @dev Excludes the protocol fee. Close-reserve calculations add the protocol-fee cap.
    /// @return rateE6 The maximum creator, insurance, and LP fee sum, scaled by 1e6.
    function maxSwapFee() external view returns (uint256 rateE6);

    /// @notice Returns the daily utilization fee rates charged to long and short takers.
    /// @dev Inputs are floored to E6 buckets and capped at 1e6; zero capacity uses 1e6. Positive utilization below
    /// one ppm arrives as zero. Evaluate each bucket as supplied. Payments reward eligible closing liquidity; the
    /// remainder accrues to reserve.
    ///
    /// @param longUtilization The long-side utilization bucket, scaled by 1e6.
    /// @param shortUtilization The short-side utilization bucket, scaled by 1e6.
    /// @return longFee The daily long-side fee rate, scaled by 1e18.
    /// @return shortFee The daily short-side fee rate, scaled by 1e18.
    function utilFees(
        uint256 longUtilization,
        uint256 shortUtilization
    )
        external
        view
        returns (uint64 longFee, uint64 shortFee);
}
