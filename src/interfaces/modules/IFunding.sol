// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { PricePair } from "../../libraries/Structs.sol";

/// @title IFunding
/// @notice Defines the signed daily funding rate for a market.
interface IFunding {
    /// @notice Returns the daily funding payment per perp, scaled by 1e18.
    /// @dev Positive funding charges longs and credits shorts; negative funding reverses the direction. The core
    /// applies the previously cached rate over each elapsed accrual interval.
    ///
    /// @param spots The current AMM price and index, scaled by 2^96.
    /// @param emas The current AMM-price and index EMAs, scaled by 2^96.
    /// @param markPrice The pricing module's current mark price, scaled by 2^96.
    /// @return The signed daily funding rate.
    function funding(PricePair calldata spots, PricePair calldata emas, uint256 markPrice) external view returns (int88);
}
