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
/// @notice Funding module that charges the EMA amm-index spread times a multiplier, capped as a percentage of the mark
///         price. Over an interval it integrates that rate along the EMA path, split where the rate meets the cap, so
///         the charge does not depend on how the interval is divided into touches.
contract Funding is IFunding, Ownable {
    using SafeCastLib for *;
    using FixedPointMathLib for uint256;
    using FixedPointMathLib for int256;
    using SignedFixedPointMathLib for int256;

    /// @notice Thrown when the configured maximum funding rate is greater than 100%.
    error MaxFundingPerDayPercentTooHigh();
    /// @notice Thrown when the funding rate multiplier is too large to safely apply.
    error FundingRateMultiplierTooHigh();

    event MaxFundingPerDayPercentSet(uint256 maxFundingPerDayPercent);
    event FundingRateMultiplierSet(uint256 fundingRateMultiplier);

    /// @dev The EMA spread path over one accrued interval: spreads in 2^96 price units, times in WAD-scaled seconds.
    struct Path {
        int256 spreadStart;
        int256 spreadEnd;
        /// @dev Spread at which the uncapped rate meets the cap.
        int256 capSpread;
        int256 cap;
        int256 multiplier;
        uint256 window;
        uint256 dtWad;
    }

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
    /// @dev Exact integral of the clamped rate along the EMA path, split at the spreads where the rate meets the cap.
    ///      The cap is held at `markPrice`, the mark at the end of the interval; inside a capped stretch the live mark
    ///      stays within the pricing module's premium band of the index, which bounds the error.
    function funding(
        PricePair memory spots,
        PricePair memory emasStart,
        uint256 markPrice,
        uint256 emaWindow,
        uint256 dt
    ) external view override returns (int88) {
        int256 cap = _cap(markPrice);
        int256 spreadStart = emasStart.ammPrice.toInt256() - emasStart.index.toInt256();
        int256 spreadEnd = spots.ammPrice.toInt256() - spots.index.toInt256();
        if (dt == 0 || spreadStart == spreadEnd) return _rate(spreadStart, cap).toInt88();

        uint256 multiplier = fundingRateMultiplier;
        if (cap == 0 || multiplier == 0) return 0;

        Path memory path = Path({
            spreadStart: spreadStart,
            spreadEnd: spreadEnd,
            capSpread: uint256(cap).fullMulDiv(Q96, multiplier).toInt256(),
            cap: cap,
            multiplier: multiplier.toInt256(),
            window: emaWindow,
            dtWad: dt * WAD
        });
        uint256 alpha = (-dt.divWad(emaWindow).toInt256()).expWad().toUint256();

        // The path is monotone, so it meets each cap level at most once; visit the crossings in path order.
        uint256 fHigh = _crossing(path, path.capSpread, alpha);
        uint256 fLow = _crossing(path, -path.capSpread, alpha);
        if (fLow > fHigh) (fHigh, fLow) = (fLow, fHigh);

        int256 integral; // WAD per day, times WAD-scaled seconds
        uint256 fPrev = WAD;
        uint256 tauPrev;
        uint256[3] memory ends = [fHigh, fLow, alpha];
        for (uint256 i; i < 3; ++i) {
            uint256 f = ends[i];
            if (i < 2 && f == 0) continue;
            // The last stretch ends at dt itself; lnWad would also reject a decay factor that rounds to zero.
            uint256 tau = i == 2 ? path.dtWad : path.window * uint256(-f.toInt256().lnWad());
            integral += _segment(path, fPrev, f, tauPrev, tau);
            (fPrev, tauPrev) = (f, tau);
        }
        return FixedPointMathLib.clamp(integral / path.dtWad.toInt256(), -cap, cap).toInt88();
    }

    /*//////////////////////////////////////////////////////////////////////////
                                      INTERNAL
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Instantaneous rate: the multiplied spread, clamped to the cap.
    function _rate(int256 spread, int256 cap) private view returns (int256) {
        int256 uncapped = spread.sFullMulDiv(fundingRateMultiplier.toInt256(), Q96, false);
        return FixedPointMathLib.clamp(uncapped, -cap, cap);
    }

    /// @dev Cap for a mark price, saturating at the largest representable rate.
    function _cap(uint256 markPrice) private view returns (int256) {
        return FixedPointMathLib.min(markPrice.fullMulDiv(maxFundingPerDayPercent, Q96), _MAX_FUNDING).toInt256();
    }

    /// @dev Decay factor e^(-t / window), WAD-scaled, at which the spread path reaches `level`, or zero when the path
    ///      does not reach it strictly inside the interval. The path runs from spreadStart (factor 1) toward spreadEnd.
    function _crossing(Path memory path, int256 level, uint256 alpha) private pure returns (uint256 f) {
        bool between = path.spreadStart < path.spreadEnd
            ? level > path.spreadStart && level < path.spreadEnd
            : level < path.spreadStart && level > path.spreadEnd;
        if (!between) return 0;
        f = (level - path.spreadEnd).abs().fullMulDiv(WAD, (path.spreadStart - path.spreadEnd).abs());
        // A factor at or below alpha is only reached once the interval has ended.
        if (f <= alpha) return 0;
    }

    /// @dev Integral of the rate over one stretch of the path on which it is either capped or linear, from decay factor
    ///      `fa` at time `tauA` down to `fb` at `tauB`, in WAD per day times WAD-scaled seconds. On a linear stretch
    ///      the spread integrates to spreadEnd * (tauB - tauA) + (spreadStart - spreadEnd) * window * (fa - fb).
    function _segment(Path memory path, uint256 fa, uint256 fb, uint256 tauA, uint256 tauB)
        private
        pure
        returns (int256)
    {
        int256 dTau = (tauB - tauA).toInt256();
        int256 drift = path.spreadStart - path.spreadEnd;
        int256 spreadMid = path.spreadEnd + drift * ((fa + fb) / 2).toInt256() / int256(WAD);
        if (spreadMid >= path.capSpread) return path.cap * dTau;
        if (spreadMid <= -path.capSpread) return -path.cap * dTau;
        int256 spreadIntegral = path.spreadEnd * dTau + drift * path.window.toInt256() * (fa - fb).toInt256();
        return spreadIntegral.sFullMulDiv(path.multiplier, Q96, false);
    }
}
