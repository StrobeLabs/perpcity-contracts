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

interface IFunding {
    /// @notice Returns the funding paid per day per unit of exposure in USD, scaled by 1e18.
    /// @param spots The current spot amm price and index value scaled by 2^96.
    /// @param emas The current amm price EMA and index value EMA scaled by 2^96.
    /// @param markPrice The current mark price produced by the pricing module, scaled by 2^96.
    /// @return funding The funding paid per day per unit of exposure in USD.
    function funding(PricePair memory spots, PricePair memory emas, uint256 markPrice) external view returns (int88);
}
