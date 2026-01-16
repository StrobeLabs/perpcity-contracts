// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IVerifierWrapper} from "../../interfaces/beacons/IVerifierWrapper.sol";
import {GBMBeacon} from "./GBMBeacon.sol";

/// @title GBMFactory
/// @notice A helper factory for deploying GBM beacons
contract GBMFactory {
    /* EVENTS */

    /// @notice Event emitted when a beacon is created
    /// @param beacon The address of the created beacon
    event BeaconCreated(address beacon);

    /* FUNCTIONS */

    /// @notice Create a GBM beacon
    /// @param verifierWrapper The verifier wrapper to use
    /// @param owner The owner of the beacon
    /// @param initialCardinalityCap The initial cardinality cap set for the beacon's time weighted average
    /// @param thresholdX96 The beacon's threshold used in binary classification of data in public signals
    /// Must be 0-1 scaled by 2^96. Example: 0.5 is represented as 39614081257132168796771975168 (0.5 * 2^96)
    /// @param sigmaBase The beacon's base volatility scaled by 1e18. Example 0.001 is represented as 0.001e18
    /// It is used to calculate SIGMA_UP_EXP_WAD and SIGMA_DOWN_EXP_WAD
    /// @param positiveRate The beacon's positive rate. Must be 0-1 scaled by 1e18. Values < 0.5 cause a downward bias,
    /// and values > 0.5 cause an upward bias
    /// @param initialIndexX96 The initial index for the GBM beacon
    /// @return beacon The address of the created beacon
    function createBeacon(
        IVerifierWrapper verifierWrapper,
        address owner,
        uint16 initialCardinalityCap,
        uint256 thresholdX96,
        uint256 scalingFactor,
        uint256 sigmaBase,
        uint256 positiveRate,
        uint256 initialIndexX96
    ) external returns (address beacon) {
        beacon = address(
            new GBMBeacon(
                verifierWrapper,
                owner,
                initialIndexX96,
                initialCardinalityCap,
                thresholdX96,
                scalingFactor,
                sigmaBase,
                positiveRate
            )
        );
        emit BeaconCreated(beacon);
    }
}
