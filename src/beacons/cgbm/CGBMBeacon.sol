// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {ITimeWeightedAvg} from "../../interfaces/ITimeWeightedAvg.sol";
import {IBeacon} from "../../interfaces/beacons/IBeacon.sol";
import {IVerifierWrapper} from "../../interfaces/beacons/IVerifierWrapper.sol";

import {UINT_Q96} from "../../libraries/Constants.sol";
import {TimeWeightedAvg} from "../../libraries/TimeWeightedAvg.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";

/// @title CGBMBeacon
/// @notice A beacon that uses a Continuous GBM model to update its data
/// @dev Unlike GBMBeacon which uses binary thresholding, CGBMBeacon uses continuous
///      predictions with magnitude-weighted movements and online class imbalance correction.
///
/// Formula:
///     i_{n+1} = i_n * exp(s * r_n)
///
///     where:
///         x_n = 2 * p_n - 1                          (normalized prediction)
///         f(z) = floor + (1 - floor) * |z|^α         (magnitude function)
///         σ_up = σ_base * (M_down / M_up)            (class-balanced up volatility)
///         σ_down = σ_base                            (down volatility)
///         r_n = f(x_n) * σ_up      if x_n > 0        (log return)
///             = -f(x_n) * σ_down   if x_n <= 0       (neutral treated as down)
///         s = scale_factor                           (amplification)
///
///     M_up and M_down are exponentially weighted sums of magnitudes:
///         M_up = Σ decay^(n-k) * f(x_k)   for all k where x_k > 0
///         M_down = Σ decay^(n-k) * f(x_k) for all k where x_k <= 0
contract CGBMBeacon is IBeacon, ITimeWeightedAvg, Ownable {
    using FixedPointMathLib for *;
    using SafeCastLib for *;
    using TimeWeightedAvg for TimeWeightedAvg.State;

    /* CONSTANTS */

    /// @notice The scale of outputs from expWad()
    uint256 internal constant WAD = 1e18;

    /// @notice Half of 2^96, used for normalization midpoint
    uint256 internal constant HALF_Q96 = 39614081257132168796771975168;
    /// @notice Half of 2^96, used for normalization midpoint
    int256 internal constant INT_HALF_Q96 = 39614081257132168796771975168;

    /* IMMUTABLES */

    /// @notice The base volatility scaled by 1e18
    uint256 public immutable SIGMA_BASE_WAD;
    /// @notice The scaling factor for log returns, scaled by 1e18
    uint256 public immutable SCALE_FACTOR_WAD;
    /// @notice The scaling factor for log returns, scaled by 1e18
    int256 public immutable INT_SCALE_FACTOR_WAD;
    /// @notice Power law exponent scaled by 1e18 (e.g., 2e18 = 2.0)
    /// @dev Only alpha = 1e18 (linear) and alpha = 2e18 (quadratic) are supported
    uint256 public immutable ALPHA_WAD;
    /// @notice Minimum magnitude floor scaled by 1e18
    uint256 public immutable FLOOR_WAD;
    /// @notice EMA decay factor scaled by 1e18 (1e18 = cumulative mode)
    uint256 public immutable DECAY_WAD;

    /// @notice The verifier wrapper used to validate proof and public signals pairs & extract data from public signals
    /// @dev The extracted data is expected to be a number from 0-1 scaled by 2^96
    IVerifierWrapper public immutable VERIFIER_WRAPPER;

    /* STORAGE */

    /// @notice The beacon's index data scaled by 2^96
    uint256 private indexX96;

    /// @notice Weighted sum of up magnitudes scaled by 1e18
    uint256 public mUpWeightedWad;
    /// @notice Weighted sum of down magnitudes scaled by 1e18
    uint256 public mDownWeightedWad;

    /// @notice The state used to track and calculate a time weighted average of `indexX96`
    TimeWeightedAvg.State public twAvgState;

    /// @notice Mapping to track used proofs
    mapping(bytes => bool) public usedProofs;
    /// @notice Mapping to track used public signals
    mapping(bytes => bool) public usedPublicSignals;

    /* ERRORS */

    /// @notice Thrown when the measurement is outside 0-1 scaled by 2^96
    error InvalidMeasurement(uint256 measurementX96);
    /// @notice Thrown when the scaling factor is 0
    error InvalidScalingFactor(uint256 scalingFactor);
    /// @notice Thrown when alpha is not 1e18 or 2e18
    error UnsupportedAlpha(uint256 alpha);
    /// @notice Thrown when decay is greater than 1e18
    error InvalidDecay(uint256 decay);
    /// @notice Thrown when floor is greater than 1e18
    error InvalidFloor(uint256 floor);

    /* CONSTRUCTOR */

    /// @notice Instantiates the CGBM beacon
    /// @param verifierWrapper The verifier wrapper used to validate proof and public signals pairs &
    /// extract data from public signals. The extracted data is expected to be a number from 0-1 scaled by 2^96
    /// @param owner The owner of the beacon
    /// @param initialIndexX96 The initial data of the beacon scaled by 2^96
    /// @param initialCardinalityCap The initial cardinality cap set for the beacon's time weighted average
    /// @param scalingFactor The beacon's scaling factor scaled by 1e18. Must be > 0.
    /// @param sigmaBase The beacon's base volatility scaled by 1e18. Example 0.001 is represented as 0.001e18
    /// @param alpha Power law exponent scaled by 1e18. Only 1e18 or 2e18 supported.
    /// @param floor Minimum magnitude floor scaled by 1e18.
    /// @param decay EMA decay factor scaled by 1e18. 1e18 = cumulative mode.
    constructor(
        IVerifierWrapper verifierWrapper,
        address owner,
        uint256 initialIndexX96,
        uint16 initialCardinalityCap,
        uint256 scalingFactor,
        uint256 sigmaBase,
        uint256 alpha,
        uint256 floor,
        uint256 decay
    ) {
        if (scalingFactor == 0) revert InvalidScalingFactor(scalingFactor);
        if (alpha != WAD && alpha != 2 * WAD) revert UnsupportedAlpha(alpha);
        if (decay > WAD) revert InvalidDecay(decay);
        if (floor > WAD) revert InvalidFloor(floor);

        SIGMA_BASE_WAD = sigmaBase;
        SCALE_FACTOR_WAD = scalingFactor;
        INT_SCALE_FACTOR_WAD = scalingFactor.toInt256();
        ALPHA_WAD = alpha;
        FLOOR_WAD = floor;
        DECAY_WAD = decay;

        VERIFIER_WRAPPER = verifierWrapper;

        _initializeOwner(owner);
        indexX96 = initialIndexX96;

        // initialize twavg state, grow list to specified cardinality, and write first observation
        twAvgState.initialize(block.timestamp.toUint32());
        twAvgState.increaseCardinalityCap(initialCardinalityCap);
        twAvgState.write(block.timestamp.toUint32(), initialIndexX96);
    }

    /* FUNCTIONS */

    /// @inheritdoc IBeacon
    function data() external view returns (uint256 index) {
        return indexX96;
    }

    /// @inheritdoc IBeacon
    /// @dev only the owner can update data. They still need to provide a valid proof and public signals pair
    function updateData(bytes calldata proof, bytes calldata publicSignals) external onlyOwner {
        if (usedProofs[proof] && usedPublicSignals[publicSignals]) revert ProofAndPublicSignalsAlreadyUsed();

        usedProofs[proof] = true;
        usedPublicSignals[publicSignals] = true;

        // proofs & public signals are verified and measurementX96 is extracted
        (bool success, uint256 measurementX96) = VERIFIER_WRAPPER.verify(proof, publicSignals);
        if (!success) revert VerificationFailed();
        if (measurementX96 > UINT_Q96) revert InvalidMeasurement(measurementX96);

        // Normalize prediction from [0, 1] scaled in Q96 to [-1, 1] scaled by WAD, then take absolute value
        uint256 absXNormWad = (measurementX96.toInt256() - INT_HALF_Q96).abs().fullMulDiv(WAD, HALF_Q96);

        mUpWeightedWad = DECAY_WAD.mulWad(mUpWeightedWad);
        mDownWeightedWad = DECAY_WAD.mulWad(mDownWeightedWad);

        // Compute magnitude using power law: f(z) = floor + (1 - floor) * |z|^α
        // Compute z^α
        // α = 1: linear
        // α = 2: quadratic
        uint256 zPowAlphaWad = (ALPHA_WAD == WAD) ? absXNormWad : absXNormWad.mulWad(absXNormWad);
        // f(z) = floor + (1 - floor) * z^α
        uint256 magnitudeWad = FLOOR_WAD + (WAD - FLOOR_WAD).mulWad(zPowAlphaWad);

        // Update weighted sums based on direction (neutral treated as down)
        (measurementX96 > HALF_Q96) ? mUpWeightedWad += magnitudeWad : mDownWeightedWad += magnitudeWad;

        // Compute sigma_ratio with fallback for cold start
        uint256 sigmaRatioWad =
            (mUpWeightedWad > 0 && mDownWeightedWad > 0) ? mDownWeightedWad.divWad(mUpWeightedWad) : WAD;

        int256 logReturnWad;
        if (measurementX96 > HALF_Q96) {
            // r = f(x) * sigma_base * sigma_ratio
            uint256 sigmaUpWad = SIGMA_BASE_WAD.mulWad(sigmaRatioWad);
            logReturnWad = int256(magnitudeWad.mulWad(sigmaUpWad));
        } else {
            // r = -f(x) * sigma_base
            logReturnWad = -int256(magnitudeWad.mulWad(SIGMA_BASE_WAD));
        }

        // Scale the log return
        int256 scaledLogReturnWad = logReturnWad.sMulWad(INT_SCALE_FACTOR_WAD);

        // Compute exp(scaledLogReturn) and apply to index
        uint256 factorWad = scaledLogReturnWad.expWad().toUint256();

        // update indexX96 and write observation to twap state
        indexX96 = indexX96.mulWad(factorWad);
        twAvgState.write(block.timestamp.toUint32(), indexX96);

        emit DataUpdated(indexX96);
    }

    /// @inheritdoc ITimeWeightedAvg
    function timeWeightedAvg(uint32 secondsAgo) external view returns (uint256 twAvgIndexX96) {
        return twAvgState.timeWeightedAvg(secondsAgo, block.timestamp.toUint32(), indexX96);
    }

    /// @inheritdoc ITimeWeightedAvg
    function increaseCardinalityCap(uint16 newCap) external {
        twAvgState.increaseCardinalityCap(newCap);
    }
}
