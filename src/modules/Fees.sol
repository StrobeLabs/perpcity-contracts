// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IFees} from "../interfaces/modules/IFees.sol";
import {E6, WAD, MAX_PROTOCOL_FEE} from "../libraries/Constants.sol";
import {PricePair} from "../libraries/Structs.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";

/// @title Fees
/// @notice Fees module with dynamic LP and utilization fees, plus flat creator, insurance, and liquidation fees.
///
/// @dev LP FEE FORMULA
/// As liquidity grows, the LP fee decays from startFee, approaching targetFee asymptotically. At any point, high
/// volatility increases the fee, up to maxFeeMultiplier * baseFee. With L the liquidity active in an executed
/// swap segment:
///
///     baseFee(L) = targetFee + (startFee - targetFee) * liquidityDecay / (L + liquidityDecay)
///
/// so baseFee(0) = startFee, baseFee(liquidityDecay) is the midpoint of startFee and targetFee, and
/// baseFee(L) -> targetFee as L -> infinity. A higher liquidityDecay means a slower decay.
///
/// Volatility is measured as the squared deviation of the spot AMM price from its EMA:
///
///     volatility = ((spot - ema) / ema)^2
///
/// and adds volatilityScaler * volatility to the base fee, capped at maxFeeMultiplier * baseFee:
///
///     lpFee(L, spot, ema) = min(baseFee(L) + volatilityScaler * volatility, maxFeeMultiplier * baseFee(L))
///
/// The cap bounds the LP fee by startFee * maxFeeMultiplier. The creator, insurance, and maximum LP fees are limited
/// to 99%, reserving the system-wide 1% protocol fee allowance so the aggregate swap fee cannot exceed 100%.
///
/// @dev UTILIZATION FEE CURVE
/// The utilization fee per day is a continuous piecewise-linear function applied independently to the long and short
/// sides. Below the target utilization the fee grows at slopeBeforeTarget. Above the target it grows at the steeper
/// slopeAfterTarget:
///
///              | u * slopeBeforeTarget                                                  if u <= target
///     fee(u) = |
///              | target * slopeBeforeTarget + (u - target) * slopeAfterTarget            if u > target
///
/// Perp supplies utilization in E6 buckets floored from openInterest / capacity. This intentionally discards less than
/// one ppm and represents positive utilization below one ppm as zero. The bucket is clamped to 100% and converted to
/// WAD before evaluation; that conversion changes the scale but does not restore discarded precision. The target,
/// slopes, and resulting fee per day are WAD-scaled. The curve passes through the origin and is continuous at the
/// target.
contract Fees is IFees, Ownable {
    using FixedPointMathLib for uint256;
    using SafeCastLib for uint256;

    /// @notice Thrown when the module's swap fees exceed the 99% available after reserving the protocol fee cap.
    error SwapFeesTooHigh();
    /// @notice Thrown when the target LP fee is greater than the start LP fee.
    error TargetFeeAboveStartFee();
    /// @notice Thrown when the liquidity decay is zero.
    error LiquidityDecayZero();
    /// @notice Thrown when the max fee multiplier is less than 100%.
    error MaxFeeMultiplierTooLow();
    /// @notice Thrown when the target utilization is not strictly between 0% and 100%.
    error InvalidTargetUtilization();
    /// @notice Thrown when the slope after the target is lower than the slope before it.
    error PostTargetSlopeTooLow();
    /// @notice Thrown when the utilization fee curve exceeds 100% per day at full utilization.
    error MaxUtilFeeTooHigh();
    /// @notice Thrown when the liquidation fee is greater than 100%.
    error LiqFeeTooHigh();

    event SwapFeesSet(uint24 cFee, uint24 insFee);
    event LpFeeConfigSet(LpFeeConfig config);
    event UtilFeeCurveSet(uint256 targetUtilization, uint256 slopeBeforeTarget, uint256 slopeAfterTarget);
    event LiqFeeSet(uint24 liqFee);

    /// @notice Parameters of the dynamic LP fee curve documented at the top of this contract.
    /// @param startFee The LP fee at zero liquidity and zero volatility, scaled by 1e6.
    /// @param targetFee The LP fee approached as liquidity grows, at zero volatility, scaled by 1e6.
    /// @param liquidityDecay The liquidity at which the base fee has decayed halfway from startFee to targetFee.
    /// @param volatilityScaler The multiplier on volatility's contribution to the fee, scaled by 1e6.
    /// @param maxFeeMultiplier The cap on the fee as a multiple of the base fee, scaled by 1e6. Example: 2e6 caps the
    /// fee at 200% of the base fee.
    struct LpFeeConfig {
        uint24 startFee;
        uint24 targetFee;
        uint128 liquidityDecay;
        uint24 volatilityScaler;
        uint24 maxFeeMultiplier;
    }

    /// @notice Converts E6 utilization buckets to WAD scaling without adding precision.
    uint256 internal constant _E6_TO_WAD = WAD / E6;

    /// @notice The fee on taker volume reserved for the market creator, scaled by 1e6.
    uint24 public cFee;
    /// @notice The fee on taker volume sent to the insurance fund, scaled by 1e6.
    uint24 public insFee;
    /// @notice The dynamic LP fee curve parameters.
    LpFeeConfig public lpFeeConfig;

    /// @notice The utilization at which the utilization fee curve changes slope, scaled by 1e18.
    uint256 public targetUtilization;
    /// @notice The utilization fee growth per unit of utilization below the target, scaled by 1e18.
    uint256 public slopeBeforeTarget;
    /// @notice The utilization fee growth per unit of utilization above the target, scaled by 1e18.
    uint256 public slopeAfterTarget;

    /// @notice The fee charged to positions on liquidation, scaled by 1e6.
    uint24 public override liqFee;

    /*//////////////////////////////////////////////////////////////////////////
                                    CONSTRUCTOR
    //////////////////////////////////////////////////////////////////////////*/

    /// @param owner The initial owner allowed to update fee parameters.
    /// @param _cFee The creator fee, scaled by 1e6.
    /// @param _insFee The insurance fee, scaled by 1e6.
    /// @param _lpFeeConfig The dynamic LP fee curve parameters.
    /// @param _targetUtilization The utilization at which the utilization fee curve changes slope, scaled by 1e18.
    /// @param _slopeBeforeTarget The utilization fee growth below the target, scaled by 1e18.
    /// @param _slopeAfterTarget The utilization fee growth above the target, scaled by 1e18.
    /// @param _liqFee The liquidation fee, scaled by 1e6.
    constructor(
        address owner,
        uint24 _cFee,
        uint24 _insFee,
        LpFeeConfig memory _lpFeeConfig,
        uint256 _targetUtilization,
        uint256 _slopeBeforeTarget,
        uint256 _slopeAfterTarget,
        uint24 _liqFee
    ) {
        _initializeOwner(owner);
        _validateSwapFeeConfiguration(_cFee, _insFee, _lpFeeConfig);
        (cFee, insFee, lpFeeConfig) = (_cFee, _insFee, _lpFeeConfig);
        emit SwapFeesSet(_cFee, _insFee);
        emit LpFeeConfigSet(_lpFeeConfig);
        _setUtilFeeCurve(_targetUtilization, _slopeBeforeTarget, _slopeAfterTarget);
        _setLiqFee(_liqFee);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                       OWNER
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Sets the fee charged to positions on liquidation.
    function setLiqFee(uint24 newLiqFee) external onlyOwner {
        _setLiqFee(newLiqFee);
    }

    /// @notice Sets the dynamic LP fee curve parameters.
    function setLpFeeConfig(LpFeeConfig calldata newLpFeeConfig) external onlyOwner {
        _validateSwapFeeConfiguration(cFee, insFee, newLpFeeConfig);
        lpFeeConfig = newLpFeeConfig;
        emit LpFeeConfigSet(newLpFeeConfig);
    }

    /// @notice Sets the creator and insurance fees charged on taker volume.
    function setSwapFees(uint24 newCFee, uint24 newInsFee) external onlyOwner {
        _validateSwapFeeConfiguration(newCFee, newInsFee, lpFeeConfig);
        (cFee, insFee) = (newCFee, newInsFee);
        emit SwapFeesSet(newCFee, newInsFee);
    }

    /// @notice Sets the shared utilization fee curve applied independently to the long and short sides.
    /// @dev Batch as `perp.touch()`, this setter, `perp.touch()` in one transaction.
    function setUtilFeeCurve(uint256 newTargetUtilization, uint256 newSlopeBeforeTarget, uint256 newSlopeAfterTarget)
        external
        onlyOwner
    {
        _setUtilFeeCurve(newTargetUtilization, newSlopeBeforeTarget, newSlopeAfterTarget);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                  MODULE INTERFACE
    //////////////////////////////////////////////////////////////////////////*/

    /// @inheritdoc IFees
    function maxSwapFee() external view returns (uint256 rateE6) {
        rateE6 = uint256(cFee) + insFee + _maxLpFee(lpFeeConfig);
    }

    /// @inheritdoc IFees
    function fees(uint128 liquidity, PricePair calldata spots, PricePair calldata emas)
        external
        view
        override
        returns (uint24, uint24, uint24)
    {
        return (cFee, insFee, _lpFee(liquidity, spots.ammPrice, emas.ammPrice));
    }

    /// @inheritdoc IFees
    function utilFees(uint256 longUtilization, uint256 shortUtilization)
        external
        view
        override
        returns (uint64 longFee, uint64 shortFee)
    {
        longFee = _utilFee(longUtilization);
        shortFee = _utilFee(shortUtilization);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                      INTERNAL
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Evaluates the LP fee formula documented at the top of this contract. The result fits in a uint24 because
    /// it is capped by startFee * maxFeeMultiplier, which _validateSwapFeeConfiguration bounds by E6.
    function _lpFee(uint128 liquidity, uint256 spot, uint256 ema) internal view returns (uint24) {
        LpFeeConfig memory config = lpFeeConfig;

        uint256 baseFee = config.targetFee
            + uint256(config.startFee - config.targetFee)
                .fullMulDiv(config.liquidityDecay, uint256(liquidity) + config.liquidityDecay);

        // volatility = ((spot / ema) - 1)^2, WAD-scaled; ema + 1 guards against division by zero
        uint256 ratio = spot.fullMulDiv(WAD, ema + 1);
        uint256 deviation = ratio > WAD ? ratio - WAD : WAD - ratio;
        uint256 volatility = deviation.fullMulDiv(deviation, WAD);
        uint256 volatilityFee = volatility.fullMulDiv(config.volatilityScaler, WAD);

        uint256 maxFee = baseFee.fullMulDiv(config.maxFeeMultiplier, E6);

        return FixedPointMathLib.min(baseFee + volatilityFee, maxFee).toUint24();
    }

    function _setLiqFee(uint24 newLiqFee) internal {
        require(newLiqFee <= E6, LiqFeeTooHigh());
        liqFee = newLiqFee;
        emit LiqFeeSet(newLiqFee);
    }

    function _setUtilFeeCurve(uint256 newTargetUtilization, uint256 newSlopeBeforeTarget, uint256 newSlopeAfterTarget)
        internal
    {
        require(newTargetUtilization != 0 && newTargetUtilization < WAD, InvalidTargetUtilization());
        require(newSlopeAfterTarget >= newSlopeBeforeTarget, PostTargetSlopeTooLow());

        uint256 maxFee = newTargetUtilization.mulWad(newSlopeBeforeTarget)
            + (WAD - newTargetUtilization).mulWad(newSlopeAfterTarget);
        require(maxFee <= WAD, MaxUtilFeeTooHigh());

        (targetUtilization, slopeBeforeTarget, slopeAfterTarget) =
        (newTargetUtilization, newSlopeBeforeTarget, newSlopeAfterTarget);
        emit UtilFeeCurveSet(newTargetUtilization, newSlopeBeforeTarget, newSlopeAfterTarget);
    }

    /// @dev Evaluates the utilization fee curve for an already-floored E6 utilization bucket. Clamping before
    /// conversion avoids overflow for arbitrary external inputs and handles the zero-capacity sentinel used by
    /// PerpLogic. Multiplication by E6_TO_WAD changes only the scale, not the precision of the supplied bucket.
    function _utilFee(uint256 utilization) internal view returns (uint64) {
        utilization = FixedPointMathLib.min(utilization, E6) * _E6_TO_WAD;

        uint256 target = targetUtilization;
        uint256 fee;
        if (utilization <= target) fee = utilization.mulWad(slopeBeforeTarget);
        else fee = target.mulWad(slopeBeforeTarget) + (utilization - target).mulWad(slopeAfterTarget);
        return fee.toUint64();
    }

    /// @dev The swap fee bound must hold for the LP fee's maximum, so the creator/insurance fees and the LP fee curve
    /// are validated together even though their setters update and emit independently.
    function _validateSwapFeeConfiguration(uint24 newCFee, uint24 newInsFee, LpFeeConfig memory newLpFeeConfig)
        internal
        pure
    {
        require(newLpFeeConfig.targetFee <= newLpFeeConfig.startFee, TargetFeeAboveStartFee());
        require(newLpFeeConfig.liquidityDecay != 0, LiquidityDecayZero());
        require(newLpFeeConfig.maxFeeMultiplier >= E6, MaxFeeMultiplierTooLow());

        require(uint256(newCFee) + newInsFee + _maxLpFee(newLpFeeConfig) <= E6 - MAX_PROTOCOL_FEE, SwapFeesTooHigh());
    }

    function _maxLpFee(LpFeeConfig memory config) internal pure returns (uint256) {
        return uint256(config.startFee).fullMulDivUp(config.maxFeeMultiplier, E6);
    }
}
