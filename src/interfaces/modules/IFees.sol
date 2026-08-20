// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {PricePair} from "../../libraries/Structs.sol";

/// @dev OVERVIEW
/// This is the interface that Fees modules must implement.
///
/// @dev SWAP FEES
/// These fees are charged to takers on any swap as a percentage of the swapped value. Together with the independently
/// configured protocol fee, their sum must be less than or equal to 1e6 (100%). The module receives the pool's active
/// liquidity and current spot/EMA prices, so any of these fees may be dynamic (e.g. decaying as liquidity grows or
/// rising with volatility). Core swap execution enforces the aggregate bound for every implementation.
/// * cFee: The fee reserved for the market creator to collect.
/// * insFee: The fee sent into the insurance fund.
/// * lpFee: The fee paid to liquidity providers.
///
/// @dev UTILIZATION FEES
/// This fee is paid from takers to makers over time based on the percentage of available capacity used. The long and
/// short fees must both be less than or equal to 1e18 (100%). It is recommended that the utilization fee curve
/// incentivizes an optimal utilization rate such that liquidity is not idle but taker open interest does not exceed
/// capacity. Perp supplies utilization as an E6 bucket floored from openInterest / capacity. The discarded fraction is
/// strictly less than one ppm, and positive utilization below one ppm is supplied as zero. Implementations must
/// evaluate the supplied bucket as-is rather than assuming it contains additional precision.
/// * longFee: The utilization fee for long positions.
/// * shortFee: The utilization fee for short positions.
///
/// @dev LIQUIDATION FEES
/// This fee is charged to takers and makers on any liquidation. It contributes to liquidation eligibility. The fee must
/// be less than or equal to 1e6 (100%).

interface IFees {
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

    /// @notice Emitted when the creator and insurance fees are set.
    event SwapFeesSet(uint24 cFee, uint24 insFee);
    /// @notice Emitted when the LP fee curve parameters are set.
    event LpFeeConfigSet(LpFeeConfig config);
    /// @notice Emitted when the utilization fee curve is set.
    event UtilFeeCurveSet(uint256 targetUtilization, uint256 slopeBeforeTarget, uint256 slopeAfterTarget);
    /// @notice Emitted when the liquidation fee is set.
    event LiqFeeSet(uint24 liqFee);

    /// @notice Parameters of the dynamic LP fee curve documented above.
    /// @param startFee The LP fee at zero liquidity and zero volatility, scaled by 1e6.
    /// @param targetFee The LP fee approached as liquidity grows, at zero volatility, scaled by 1e6.
    /// @param liquidityDecay The liquidity at which the base fee has decayed halfway from startFee to targetFee.
    /// @param volatilityScaler The multiplier on volatility's contribution to the fee, scaled by 1e6.
    /// @param maxFeeMultiplier The cap on the fee as a multiple of the base fee, scaled by 1e6. Example: 2e6 caps
    /// the fee at 200% of the base fee.
    struct LpFeeConfig {
        uint24 startFee;
        uint24 targetFee;
        uint128 liquidityDecay;
        uint24 volatilityScaler;
        uint24 maxFeeMultiplier;
    }

    /// @notice Returns the fee on taker volume reserved for the market creator, scaled by 1e6.
    function cFee() external view returns (uint24);

    /// @notice Returns the fee on taker volume sent to the insurance fund, scaled by 1e6.
    function insFee() external view returns (uint24);

    /// @notice Returns the parameters of the dynamic LP fee curve.
    /// @return startFee The LP fee at zero liquidity and zero volatility, scaled by 1e6.
    /// @return targetFee The LP fee approached as liquidity grows, at zero volatility, scaled by 1e6.
    /// @return liquidityDecay The liquidity at which the base fee has decayed halfway from startFee to targetFee.
    /// @return volatilityScaler The multiplier on volatility's contribution to the fee, scaled by 1e6.
    /// @return maxFeeMultiplier The cap on the fee as a multiple of the base fee, scaled by 1e6.
    function lpFeeConfig()
        external
        view
        returns (
            uint24 startFee,
            uint24 targetFee,
            uint128 liquidityDecay,
            uint24 volatilityScaler,
            uint24 maxFeeMultiplier
        );

    /// @notice Returns the utilization at which the utilization fee curve changes slope, scaled by 1e18.
    function targetUtilization() external view returns (uint256);

    /// @notice Returns the utilization fee growth per unit of utilization below the target, scaled by 1e18.
    function slopeBeforeTarget() external view returns (uint256);

    /// @notice Returns the utilization fee growth per unit of utilization above the target, scaled by 1e18.
    function slopeAfterTarget() external view returns (uint256);

    /// @notice Returns the fees charged on taker volume.
    /// @dev All fees are scaled by 1e6.
    /// @param liquidity The pool's active liquidity before the swap.
    /// @param spots The current spot amm price and index value, scaled by 2^96.
    /// @param emas The current EMA amm price and index value, scaled by 2^96.
    /// @return cFee The creator fee.
    /// @return insFee The insurance fee.
    /// @return lpFee The liquidity provider fee.
    function fees(uint128 liquidity, PricePair memory spots, PricePair memory emas)
        external
        view
        returns (uint24 cFee, uint24 insFee, uint24 lpFee);

    /// @notice Returns the utilization fees charged to takers per day.
    /// @dev Inputs are utilization buckets floored to 1e6 precision; outputs are scaled by 1e18.
    /// @param longUtilization Floored long-side utilization, scaled by 1e6.
    /// @param shortUtilization Floored short-side utilization, scaled by 1e6.
    /// @return longFee The long-side utilization fee per day, scaled by 1e18.
    /// @return shortFee The short-side utilization fee per day, scaled by 1e18.
    function utilFees(uint256 longUtilization, uint256 shortUtilization)
        external
        view
        returns (uint64 longFee, uint64 shortFee);

    /// @notice Returns the fee to charge positions on liquidation.
    /// @dev The fee is scaled by 1e6.
    /// @return fee The liquidation fee.
    function liqFee() external view returns (uint24);
}
