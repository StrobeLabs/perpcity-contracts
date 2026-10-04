// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {PricePair} from "../../libraries/Structs.sol";

/// @dev OVERVIEW
/// This is the interface that Funding modules must implement.
///
/// @dev FUNDING RATE
/// The funding rate is the rate at which funding is paid per day per unit of exposure in USD.
/// If funding is positive, long exposed positions pay funding to short exposed positions.
/// If funding is negative, short exposed positions pay funding to long exposed positions.
/// @dev GUIDELINES
/// The absolute funding rate must be less than or equal to 1e18 (100%). It should also incentivize trades which bring
/// the perp price toward the index price. For example, if the perp price is greater than the index price, the funding
/// rate should be positive. If the perp price is less than the index, it should be negative.
/// @dev ACCRUAL
/// The market settles an elapsed interval during which the spots were constant and the EMAs relaxed from `emasStart`
/// toward the spots with decay e^(-t / emaWindow). The module returns the time average of its rate along that path and
/// the market charges it times the elapsed time, so the result must be additive over any split of the interval.
/// Returning the rate at a single point of the path lets callers choose checkpoints that favour them. `dt == 0`
/// requests the instantaneous rate at `emasStart`.

interface IFunding {
    /// @notice Returns the funding paid per day per unit of exposure in USD, scaled by 1e18, averaged over the elapsed
    /// interval.
    /// @param spots The spot amm price and index scaled by 2^96, constant over the interval.
    /// @param emasStart The amm price and index EMAs at the start of the interval, scaled by 2^96.
    /// @param markPrice The pricing module's mark at the end of the interval, scaled by 2^96.
    /// @param emaWindow The EMA decay timescale in seconds.
    /// @param dt The elapsed interval in seconds; zero returns the instantaneous rate at `emasStart`.
    function funding(
        PricePair memory spots,
        PricePair memory emasStart,
        uint256 markPrice,
        uint256 emaWindow,
        uint256 dt
    ) external view returns (int88);
}
