// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IFees} from "../interfaces/modules/IFees.sol";
import {E6, WAD} from "../libraries/Constants.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";

/// @title Fees
/// @notice Fees module with fixed swap/liquidation fees and a dynamic, utilization-based fee paid from takers to
/// makers over time.
///
/// @dev UTILIZATION FEE CURVE
/// The utilization fee per day is a piecewise-linear ("kinked") function of utilization, applied independently to the
/// long and short sides. Below the target utilization the fee grows slowly, keeping taker costs low while liquidity
/// is underused. Above the target it grows steeply, compensating makers for the risk of taker open interest
/// approaching capacity and pushing utilization back toward the target.
///
/// With u the utilization, u* the target utilization, s1 the slope before the target, and s2 the slope after it
/// (all WAD-scaled):
///
///              | u * s1                      if u <= u*
///     fee(u) = |
///              | u* * s1 + (u - u*) * s2     if u > u*
///
/// Utilization is clamped to 100% before evaluating the curve, so the maximum fee per day is:
///
///     maxFee = u* * s1 + (1 - u*) * s2
///
/// which is required to be at most WAD (100% per day). The second branch adds the post-kink slope on top of the fee
/// accrued up to the kink, so the curve is continuous at u = u* by construction.
contract Fees is IFees, Ownable {
    using FixedPointMathLib for uint256;

    /// @notice Thrown when the swap fees sum to more than 100%.
    error SwapFeesTooHigh();
    /// @notice Thrown when the liquidation fee is greater than 100%.
    error LiqFeeTooHigh();
    /// @notice Thrown when the target utilization is greater than 100%.
    error TargetUtilizationTooHigh();
    /// @notice Thrown when the fee curve exceeds 100% per day at full utilization.
    error MaxUtilFeeTooHigh();

    event SwapFeesSet(uint24 cFee, uint24 insFee, uint24 lpFee);
    event LiqFeeSet(uint24 liqFee);
    event UtilFeeCurveSet(uint256 targetUtilization, uint256 slopeBeforeTarget, uint256 slopeAfterTarget);

    /// @notice Converts a 1e6-scaled utilization into a WAD-scaled one.
    uint256 internal constant E6_TO_WAD = WAD / E6;

    /// @notice The fee on taker volume reserved for the market creator, scaled by 1e6.
    uint24 public cFee;
    /// @notice The fee on taker volume sent to the insurance fund, scaled by 1e6.
    uint24 public insFee;
    /// @notice The fee on taker volume paid to liquidity providers, scaled by 1e6.
    uint24 public lpFee;
    /// @notice The fee charged to positions on liquidation, scaled by 1e6.
    uint24 public liqFee;

    /// @notice The utilization at which the fee curve kinks, WAD-scaled. Example: 0.7e18 is 70%.
    uint256 public targetUtilization;
    /// @notice The fee growth per unit of utilization below the target, WAD-scaled.
    uint256 public slopeBeforeTarget;
    /// @notice The fee growth per unit of utilization above the target, WAD-scaled.
    uint256 public slopeAfterTarget;

    /// @param owner The initial owner allowed to update fee parameters.
    /// @param _cFee The creator fee, scaled by 1e6.
    /// @param _insFee The insurance fee, scaled by 1e6.
    /// @param _lpFee The liquidity provider fee, scaled by 1e6.
    /// @param _liqFee The liquidation fee, scaled by 1e6.
    /// @param _targetUtilization The utilization at which the fee curve kinks, WAD-scaled.
    /// @param _slopeBeforeTarget The fee growth per unit of utilization below the target, WAD-scaled.
    /// @param _slopeAfterTarget The fee growth per unit of utilization above the target, WAD-scaled.
    constructor(
        address owner,
        uint24 _cFee,
        uint24 _insFee,
        uint24 _lpFee,
        uint24 _liqFee,
        uint256 _targetUtilization,
        uint256 _slopeBeforeTarget,
        uint256 _slopeAfterTarget
    ) {
        _initializeOwner(owner);
        _setSwapFees(_cFee, _insFee, _lpFee);
        _setLiqFee(_liqFee);
        _setUtilFeeCurve(_targetUtilization, _slopeBeforeTarget, _slopeAfterTarget);
    }

    /// @notice Sets the fees charged on taker volume.
    function setSwapFees(uint24 newCFee, uint24 newInsFee, uint24 newLpFee) external onlyOwner {
        _setSwapFees(newCFee, newInsFee, newLpFee);
    }

    /// @notice Sets the fee charged to positions on liquidation.
    function setLiqFee(uint24 newLiqFee) external onlyOwner {
        _setLiqFee(newLiqFee);
    }

    /// @notice Sets the utilization fee curve parameters.
    /// @param newTargetUtilization The utilization at which the fee curve kinks, WAD-scaled.
    /// @param newSlopeBeforeTarget The fee growth per unit of utilization below the target, WAD-scaled.
    /// @param newSlopeAfterTarget The fee growth per unit of utilization above the target, WAD-scaled.
    function setUtilFeeCurve(uint256 newTargetUtilization, uint256 newSlopeBeforeTarget, uint256 newSlopeAfterTarget)
        external
        onlyOwner
    {
        _setUtilFeeCurve(newTargetUtilization, newSlopeBeforeTarget, newSlopeAfterTarget);
    }

    /// @inheritdoc IFees
    function fees() external view returns (uint24, uint24, uint24) {
        return (cFee, insFee, lpFee);
    }

    /// @inheritdoc IFees
    function utilFees(uint256 longUtilization, uint256 shortUtilization)
        external
        view
        returns (uint64 longFee, uint64 shortFee)
    {
        longFee = uint64(_utilFee(longUtilization * E6_TO_WAD));
        shortFee = uint64(_utilFee(shortUtilization * E6_TO_WAD));
    }

    /// @dev Evaluates the fee curve documented at the top of this contract for a WAD-scaled utilization.
    /// The result fits in a uint64 because _setUtilFeeCurve bounds the curve's maximum by WAD.
    function _utilFee(uint256 utilization) internal view returns (uint256) {
        if (utilization > WAD) utilization = WAD;

        uint256 target = targetUtilization;
        if (utilization <= target) return utilization.mulWad(slopeBeforeTarget);
        return target.mulWad(slopeBeforeTarget) + (utilization - target).mulWad(slopeAfterTarget);
    }

    function _setSwapFees(uint24 newCFee, uint24 newInsFee, uint24 newLpFee) internal {
        require(uint256(newCFee) + newInsFee + newLpFee <= E6, SwapFeesTooHigh());
        (cFee, insFee, lpFee) = (newCFee, newInsFee, newLpFee);
        emit SwapFeesSet(newCFee, newInsFee, newLpFee);
    }

    function _setLiqFee(uint24 newLiqFee) internal {
        require(newLiqFee <= E6, LiqFeeTooHigh());
        liqFee = newLiqFee;
        emit LiqFeeSet(newLiqFee);
    }

    function _setUtilFeeCurve(uint256 newTargetUtilization, uint256 newSlopeBeforeTarget, uint256 newSlopeAfterTarget)
        internal
    {
        require(newTargetUtilization <= WAD, TargetUtilizationTooHigh());

        uint256 maxFee = newTargetUtilization.mulWad(newSlopeBeforeTarget)
            + (WAD - newTargetUtilization).mulWad(newSlopeAfterTarget);
        require(maxFee <= WAD, MaxUtilFeeTooHigh());

        targetUtilization = newTargetUtilization;
        slopeBeforeTarget = newSlopeBeforeTarget;
        slopeAfterTarget = newSlopeAfterTarget;
        emit UtilFeeCurveSet(newTargetUtilization, newSlopeBeforeTarget, newSlopeAfterTarget);
    }
}
