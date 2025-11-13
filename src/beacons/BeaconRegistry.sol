// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IBeacon} from "../interfaces/beacons/IBeacon.sol";
import {IBeaconRegistry} from "../interfaces/beacons/IBeaconRegistry.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";

/// @title BeaconRegistry
/// @notice A registry for beacons
contract BeaconRegistry is IBeaconRegistry, Ownable {
    /* STORAGE */

    /// @notice A mapping of beacon addresses to their registration status
    mapping(IBeacon beacon => bool registered) public beacons;

    /* CONSTRUCTOR */

    /// @notice Instantiates the BeaconRegistry
    /// @param owner The owner of the BeaconRegistry
    constructor(address owner) {
        _initializeOwner(owner);
    }

    /* FUNCTIONS */

    /// @inheritdoc IBeaconRegistry
    /// @dev Only the owner can register beacons. They should ensure the beacon is valid before registering it.
    function registerBeacon(IBeacon beacon) external onlyOwner {
        beacons[beacon] = true;
        emit BeaconRegistered(beacon, IBeacon(beacon).data());
    }

    /// @inheritdoc IBeaconRegistry
    /// @dev Only the owner can unregister beacons
    function unregisterBeacon(IBeacon beacon) external onlyOwner {
        beacons[beacon] = false;
        emit BeaconUnregistered(beacon, IBeacon(beacon).data());
    }

    /// @inheritdoc IBeaconRegistry
    function isBeaconRegistered(IBeacon beacon) external view returns (bool isRegistered) {
        return beacons[beacon];
    }
}
