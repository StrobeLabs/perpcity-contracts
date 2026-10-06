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
/// @notice Funding module that calculates an EMA mark-index spread, capped as a percentage of the spot index.
contract Funding is IFunding, Ownable {
    using SafeCastLib for *;
    using FixedPointMathLib for *;
    using SignedFixedPointMathLib for int256;

    /// @notice Thrown when the configured maximum funding rate is greater than 100%.
    error MaxFundingPerDayPercentTooHigh();
    /// @notice Thrown when the funding rate multiplier is too large to safely apply.
    error FundingRateMultiplierTooHigh();

    event MaxFundingPerDayPercentSet(uint256 maxFundingPerDayPercent);
    event FundingRateMultiplierSet(uint256 fundingRateMultiplier);

    uint256 internal constant _MAX_FUNDING_RATE_MULTIPLIER = type(uint128).max;
    uint256 internal constant _MAX_FUNDING = uint256(uint88(type(int88).max));

    /// @notice Maximum absolute funding paid per day as a WAD-scaled percentage of the spot index.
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
    /// @dev The cap reads the spot index, which accrual holds constant over an interval, so the uncapped rate is affine
    /// in the EMAs and `averageFunding` can integrate it exactly.
    function funding(PricePair calldata spots, PricePair calldata emas, uint256)
        external
        view
        override
        returns (int88)
    {
        int256 cap = _maxFunding(spots.index).toInt256();
        return _uncapped(emas, fundingRateMultiplier).clamp(-cap, cap).toInt88();
    }

    /// @inheritdoc IFunding
    /// @dev With constant spots the EMAs relax toward them by the decay factor f = e^(-t / emaWindow), so the uncapped
    /// rate moves monotonically from its value at `emas` toward its value at `spots`, affine in f. The path is split
    /// where it meets a cap, and each stretch is charged the rate at its time-averaged decay factor, clamped: exact on
    /// an affine stretch, and the cap on a capped one. Splitting the interval therefore cannot change the integral.
    function averageFunding(PricePair calldata spots, PricePair calldata emas, uint256 emaWindow, uint256 dt)
        external
        view
        override
        returns (int88)
    {
        uint256 multiplier = fundingRateMultiplier;
        int256 cap = _maxFunding(spots.index).toInt256();
        int256 rateSpot = _uncapped(spots, multiplier);
        int256 rateStart = _uncapped(emas, multiplier);
        uint256 alpha = (-dt.divWad(emaWindow).toInt256()).expWad().toUint256();
        int256 rateEnd = _rateAt(rateStart, rateSpot, alpha);

        // Decay factors at which the path meets each cap strictly inside the interval, earliest (largest) first.
        uint256 f1 = _crossing(cap, rateStart, rateEnd, rateSpot);
        uint256 f2 = _crossing(-cap, rateStart, rateEnd, rateSpot);
        if (f2 > f1) (f1, f2) = (f2, f1);

        uint256 dtWad = dt * WAD;
        int256 weighted; // rate times WAD-scaled seconds
        uint256 fPrev = WAD;
        uint256 tPrev;
        uint256[3] memory ends = [f1, f2, alpha];
        for (uint256 i; i < 3; ++i) {
            uint256 f = ends[i];
            uint256 t = dtWad;
            if (i < 2) {
                // No crossing, a repeated one, or one that rounds onto an end of the interval.
                if (f <= alpha) continue;
                t = emaWindow * uint256(-f.toInt256().lnWad());
                if (t <= tPrev || t >= dtWad) continue;
            }
            // The stretch's time-averaged decay factor is emaWindow * (fPrev - f) / (t - tPrev), capped against rounding.
            uint256 avgDecay = (emaWindow * (fPrev - f)).fullMulDiv(WAD, t - tPrev).min(WAD);
            weighted += _rateAt(rateStart, rateSpot, avgDecay).clamp(-cap, cap) * (t - tPrev).toInt256();
            (fPrev, tPrev) = (f, t);
        }
        return (weighted / dtWad.toInt256()).toInt88();
    }

    /*//////////////////////////////////////////////////////////////////////////
                                      INTERNAL
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev The cap at `index`, saturating at the largest representable rate.
    function _maxFunding(uint256 index) private view returns (uint256) {
        return FixedPointMathLib.min(index.fullMulDiv(maxFundingPerDayPercent, Q96), _MAX_FUNDING);
    }

    /// @dev The uncapped rate at `pair`: its amm-index spread times `multiplier`.
    function _uncapped(PricePair calldata pair, uint256 multiplier) private pure returns (int256) {
        int256 spread = pair.ammPrice.toInt256() - pair.index.toInt256();
        return spread.sFullMulDiv(multiplier.toInt256(), Q96, false);
    }

    /// @dev The uncapped rate at WAD-scaled decay factor `decay` on its way from `start` toward `spot`.
    function _rateAt(int256 start, int256 spot, uint256 decay) private pure returns (int256) {
        return spot + (start - spot) * decay.toInt256() / int256(WAD);
    }

    /// @dev Decay factor at which the uncapped rate, moving from `start` toward `spot` and reaching `end` when the
    /// interval closes, passes `level` strictly inside the interval, or zero if it does not.
    function _crossing(int256 level, int256 start, int256 end, int256 spot) private pure returns (uint256) {
        if (start < end ? level <= start || level >= end : level >= start || level <= end) return 0;
        return level.dist(spot).fullMulDiv(WAD, start.dist(spot));
    }
}
