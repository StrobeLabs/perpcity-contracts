// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {PricePair} from "../libraries/Structs.sol";
import {Q96, Q128, WAD, ONE_DAY} from "../libraries/Constants.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";
import {IFunding} from "../interfaces/modules/IFunding.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SignedFixedPointMathLib} from "../libraries/SignedFixedPointMathLib.sol";

/// @title Funding
/// @notice Funding module that calculates an EMA mark-index spread, capped as a percentage of the spot index.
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

    // One Q96 price atom changes the uncapped WAD rate by at most one atom.
    uint256 internal constant _MAX_FUNDING_RATE_MULTIPLIER = Q96;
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
    function funding(PricePair calldata spots, PricePair calldata emas, uint256)
        external
        view
        override
        returns (int88)
    {
        int256 cap = _maxFunding(spots.index);
        return FixedPointMathLib.clamp(_uncapped(emas), -cap, cap).toInt88();
    }

    /// @inheritdoc IFunding
    function accruedFunding(
        PricePair calldata spots,
        PricePair calldata emas,
        uint256 emaWindow,
        uint256 dt,
        uint256 decayX128
    ) external view override returns (int256) {
        int256 cap = _maxFunding(spots.index);
        if (dt == 0 || cap == 0 || fundingRateMultiplier == 0) return 0;

        int256 start = _uncapped(emas);
        int256 spot = _uncapped(spots);
        uint256 duration = dt * WAD;
        if (start == spot) return _toCumulative(FixedPointMathLib.clamp(start, -cap, cap) * int256(duration));

        // Normalize to a decreasing curve; the increasing case is its sign-reversed counterpart.
        bool negative = start < spot;
        if (negative) (start, spot) = (-start, -spot);
        int256 weighted;
        if (spot >= cap) {
            weighted = cap * int256(duration);
        } else if (start <= -cap) {
            weighted = -cap * int256(duration);
        } else {
            int256 end = spot + (start - spot).sFullMulDiv(int256(decayX128), Q128, false);
            uint256 from = start > cap ? _crossing(start, spot, cap, emaWindow).min(duration) : 0;
            uint256 to = spot < -cap ? _crossing(start, spot, -cap, emaWindow).min(duration) : duration;
            weighted = cap * (int256(from) - int256(duration - to));
            if (to > from) {
                int256 left = FixedPointMathLib.min(start, cap);
                int256 right = to == duration ? FixedPointMathLib.clamp(end, -cap, left) : -cap;
                uint256 decay = from == 0 && to == duration
                    ? decayX128.fullMulDiv(WAD, Q128)
                    : uint256(FixedPointMathLib.expWad(-int256((to - from) / emaWindow)));
                weighted += right * int256(to - from) + (left - right)
                    * int256(_endpointWeight(to - from, emaWindow, decay));
            }
        }
        return _toCumulative(negative ? -weighted : weighted);
    }

    /// @dev Crossing time in WAD seconds. Taking the logs separately preserves ratios smaller than one WAD atom.
    function _crossing(int256 start, int256 spot, int256 level, uint256 window) private pure returns (uint256) {
        return uint256(FixedPointMathLib.lnWad(start - spot) - FixedPointMathLib.lnWad(level - spot)) * window;
    }

    /// @dev Start-minus-end weight in WAD seconds: window - duration/(exp(duration/window)-1).
    /// The small-x series avoids cancellation; endpoint rates stay bounded by the cap.
    function _endpointWeight(uint256 duration, uint256 window, uint256 decay) private pure returns (uint256) {
        uint256 x = duration / window;
        if (x < 0.01e18) {
            uint256 x2 = x.mulWad(x);
            uint256 average = WAD / 2 - x / 12 + x.mulWad(x2) / 720 - x.mulWad(x2).mulWad(x2) / 30240;
            return duration.fullMulDiv(average, WAD);
        }
        return window * WAD - duration.fullMulDiv(decay, WAD - decay);
    }

    function _uncapped(PricePair calldata pair) private view returns (int256) {
        // uint128 prices and multiplier <= Q96 bound this signed product below 2^224.
        return
            (int256(uint256(pair.ammPrice)) - int256(uint256(pair.index))) * int256(fundingRateMultiplier) / int256(Q96);
    }

    function _maxFunding(uint128 index) private view returns (int256) {
        return int256(FixedPointMathLib.min(uint256(index) * maxFundingPerDayPercent / Q96, _MAX_FUNDING));
    }

    /// @dev Convert WAD rate times WAD seconds directly into per-perp X96 funding, with only one final rounding.
    function _toCumulative(int256 weighted) private pure returns (int256) {
        return weighted.sFullMulDiv(int256(Q96), WAD * WAD * ONE_DAY, false);
    }
}
