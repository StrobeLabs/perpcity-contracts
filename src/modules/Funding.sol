// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {PricePair} from "../libraries/Structs.sol";
import {Q96, WAD} from "../libraries/Constants.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";
import {IFunding} from "../interfaces/modules/IFunding.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SignedFixedPointMathLib} from "../libraries/SignedFixedPointMathLib.sol";

/// @title Funding
/// @notice Funding module that calculates an EMA mark-index spread, capped as a percentage of the current mark price.
contract Funding is IFunding, Ownable {
    using SafeCastLib for *;
    using FixedPointMathLib for uint256;
    using SignedFixedPointMathLib for int256;

    /// @notice Thrown when the configured maximum funding rate is greater than 100%.
    error MaxFundingPerDayPercentTooHigh();
    /// @notice Thrown when the funding rate multiplier is too large to safely apply.
    error FundingRateMultiplierTooHigh();

    event MaxFundingPerDayPercentSet(uint256 maxFundingPerDayPercent);
    event FundingRateMultiplierSet(uint256 fundingRateMultiplier);

    uint256 internal constant _MAX_FUNDING_RATE_MULTIPLIER = type(uint128).max;
    uint256 internal constant _MAX_FUNDING = uint256(uint88(type(int88).max));

    /// @notice Maximum absolute funding paid per day as a WAD-scaled percentage of the current mark price.
    uint256 public maxFundingPerDayPercent;
    /// @notice WAD-scaled multiplier applied to the EMA mark-index spread before capping.
    uint256 public fundingRateMultiplier;

    /*//////////////////////////////////////////////////////////////////////////
                                    CONSTRUCTOR
    //////////////////////////////////////////////////////////////////////////*/

    /// @param owner The initial owner allowed to update funding parameters.
    /// @param _maxFundingPerDayPercent WAD-scaled max daily funding percentage. Example: 0.05e18 is 5%.
    /// @param _fundingRateMultiplier WAD-scaled spread multiplier. Example: 1e18 leaves the spread unchanged.
    constructor(address owner, uint256 _maxFundingPerDayPercent, uint256 _fundingRateMultiplier) {
        _initializeOwner(owner);

        require(_maxFundingPerDayPercent <= WAD, MaxFundingPerDayPercentTooHigh());
        maxFundingPerDayPercent = _maxFundingPerDayPercent;
        emit MaxFundingPerDayPercentSet(_maxFundingPerDayPercent);

        require(_fundingRateMultiplier <= _MAX_FUNDING_RATE_MULTIPLIER, FundingRateMultiplierTooHigh());
        fundingRateMultiplier = _fundingRateMultiplier;
        emit FundingRateMultiplierSet(_fundingRateMultiplier);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                       OWNER
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Sets the WAD-scaled multiplier applied to the EMA mark-index spread before capping.
    /// @dev Batch as `perp.touch()`, this setter, `perp.touch()` in one transaction.
    function setFundingRateMultiplier(uint256 newFundingRateMultiplier) external onlyOwner {
        require(newFundingRateMultiplier <= _MAX_FUNDING_RATE_MULTIPLIER, FundingRateMultiplierTooHigh());
        fundingRateMultiplier = newFundingRateMultiplier;
        emit FundingRateMultiplierSet(newFundingRateMultiplier);
    }

    /// @notice Sets the maximum absolute funding paid per day.
    /// @dev Batch as `perp.touch()`, this setter, `perp.touch()` in one transaction.
    /// @param newMaxFundingPerDayPercent WAD-scaled max daily funding percentage. Example: 0.05e18 is 5%.
    function setMaxFundingPerDayPercent(uint256 newMaxFundingPerDayPercent) external onlyOwner {
        require(newMaxFundingPerDayPercent <= WAD, MaxFundingPerDayPercentTooHigh());
        maxFundingPerDayPercent = newMaxFundingPerDayPercent;
        emit MaxFundingPerDayPercentSet(newMaxFundingPerDayPercent);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                  MODULE INTERFACE
    //////////////////////////////////////////////////////////////////////////*/

    /// @inheritdoc IFunding
    function funding(PricePair calldata, PricePair calldata emas, uint256 markPrice)
        external
        view
        override
        returns (int88)
    {
        int256 emaSpread = emas.ammPrice.toInt256() - emas.index.toInt256();
        int256 uncapped = emaSpread.sFullMulDiv(fundingRateMultiplier.toInt256(), Q96, false);
        int256 maxFunding =
            FixedPointMathLib.min(markPrice.fullMulDiv(maxFundingPerDayPercent, Q96), _MAX_FUNDING).toInt256();

        return FixedPointMathLib.clamp(uncapped, -maxFunding, maxFunding).toInt88();
    }
}
