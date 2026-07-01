// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {WAD} from "../libraries/Constants.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";
import {IPricing} from "../interfaces/modules/IPricing.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";

/// @title Pricing
/// @notice Pricing module that averages the premium-adjusted index with the current amm price, clamped into a
///         configurable band around the index: fairPrice = (index + emaAmmPrice - emaIndex + ammPrice) / 2.
/// @dev The band anchors the mark price to the oracle index so a manipulated or dislocated amm price cannot
///      drag the mark (and with it PnL, position value, and liquidation eligibility) arbitrarily far from the
///      index between beacon updates.
contract Pricing is IPricing, Ownable {
    using FixedPointMathLib for uint256;

    /// @notice Thrown when the configured maximum deviation is 100% or more.
    error MaxDeviationPercentTooHigh();

    event MaxDeviationPercentSet(uint256 maxDeviationPercent);

    /// @notice Maximum deviation of the fair price from the index as a WAD-scaled percentage of the index.
    uint256 public maxDeviationPercent;

    /// @param owner The initial owner allowed to update pricing parameters.
    /// @param _maxDeviationPercent WAD-scaled max deviation from the index. Example: 0.05e18 is 5%.
    constructor(address owner, uint256 _maxDeviationPercent) {
        _initializeOwner(owner);

        if (_maxDeviationPercent >= WAD) revert MaxDeviationPercentTooHigh();
        maxDeviationPercent = _maxDeviationPercent;
        emit MaxDeviationPercentSet(_maxDeviationPercent);
    }

    /// @notice Sets the maximum deviation of the fair price from the index.
    /// @param newMaxDeviationPercent WAD-scaled max deviation from the index. Example: 0.05e18 is 5%.
    function setMaxDeviationPercent(uint256 newMaxDeviationPercent) external onlyOwner {
        if (newMaxDeviationPercent >= WAD) revert MaxDeviationPercentTooHigh();
        maxDeviationPercent = newMaxDeviationPercent;
        emit MaxDeviationPercentSet(newMaxDeviationPercent);
    }

    /// @inheritdoc IPricing
    /// @dev The premium-adjusted index (index + emaAmmPrice - emaIndex) is floored at zero, matching the
    ///      formula's intent of adding the EMA premium to the index without letting a deeply negative EMA
    ///      spread produce a negative price term. The averaged result is then clamped into
    ///      [index * (1 - maxDeviationPercent), index * (1 + maxDeviationPercent)] and floored at 1, since
    ///      the mark price must be nonzero and a reverting pricing module would freeze every market action.
    function fairPrice(uint256 ammPrice, uint256 index, uint256 emaAmmPrice, uint256 emaIndex)
        external
        view
        returns (uint256)
    {
        // premium-adjusted index: index + (emaAmmPrice - emaIndex), floored at zero
        uint256 adjustedIndex = index + emaAmmPrice;
        uint256 premiumAdjusted = adjustedIndex > emaIndex ? adjustedIndex - emaIndex : 0;

        // fair = (premiumAdjusted + ammPrice) / 2
        uint256 fair = premiumAdjusted.avg(ammPrice);

        // clamp into the index-anchored deviation band
        uint256 deviation = index.fullMulDiv(maxDeviationPercent, WAD);
        fair = fair.clamp(index - deviation, index + deviation);

        // the mark price must be a valid nonzero price
        return fair == 0 ? 1 : fair;
    }
}
