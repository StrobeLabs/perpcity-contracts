// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IVerifierWrapper} from "../../interfaces/beacons/IVerifierWrapper.sol";
import {CGBMBeacon} from "./CGBMBeacon.sol";

/// @title CGBMBeaconFactory
/// @notice A helper factory for deploying CGBM beacons
contract CGBMBeaconFactory {
    /* EVENTS */

    /// @notice Event emitted when a beacon is created
    /// @param beacon The address of the created beacon
    event BeaconCreated(address beacon);

    /* FUNCTIONS */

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
    function createBeacon(
        IVerifierWrapper verifierWrapper,
        address owner,
        uint256 initialIndexX96,
        uint16 initialCardinalityCap,
        uint256 scalingFactor,
        uint256 sigmaBase,
        uint256 alpha,
        uint256 floor,
        uint256 decay
    ) external returns (address beacon) {
        beacon = address(
            new CGBMBeacon(
                verifierWrapper,
                owner,
                initialIndexX96,
                initialCardinalityCap,
                scalingFactor,
                sigmaBase,
                alpha,
                floor,
                decay
            )
        );
        emit BeaconCreated(beacon);
    }
}
