// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {PricePair} from "../../libraries/Structs.sol";

/// @dev OVERVIEW
/// This is the interface that Funding modules must implement.
///
/// @dev FUNDING RATE
/// The funding rate is the USD paid per day per perp of exposure, scaled by 1e18.
/// If funding is positive, long exposed positions pay funding to short exposed positions.
/// If funding is negative, short exposed positions pay funding to long exposed positions.
/// @dev GUIDELINES
/// Funding modules should cap the absolute USD rate relative to the index and incentivize trades which bring
/// the perp price toward the index price. For example, if the perp price is greater than the index price, the funding
/// rate should be positive. If the perp price is less than the index, it should be negative.

interface IFunding {
    /// @notice Returns the USD funding paid per day per perp of exposure, scaled by 1e18.
    /// @param spots The current spot amm price and index value scaled by 2^96.
    /// @param emas The current amm price EMA and index value EMA scaled by 2^96.
    /// @param markPrice The current mark price produced by the pricing module, scaled by 2^96.
    function funding(PricePair calldata spots, PricePair calldata emas, uint256 markPrice) external view returns (int88);

    /// @notice Integrates funding over a constant-spot EMA path; returns per-perp funding scaled by 2^96.
    /// @dev Must be additive over subdivisions, up to numerical rounding. Parameter updates must be checkpointed
    /// atomically with touch/change/touch; otherwise live parameters apply to the pending interval.
    /// @param spots Spot prices held constant over the lazily observed interval, scaled by 2^96.
    /// @param emas EMA prices at the start of the interval, scaled by 2^96.
    /// @param emaWindow EMA time constant in seconds.
    /// @param dt Elapsed seconds.
    /// @param decayX128 Precomputed exp(-dt/emaWindow), scaled by 2^128; shared with the market's EMA calculation.
    function accruedFunding(
        PricePair calldata spots,
        PricePair calldata emas,
        uint256 emaWindow,
        uint256 dt,
        uint256 decayX128
    ) external view returns (int256);
}
