// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IBeacon} from "./IBeacon.sol";

/// @title IBeaconRegistry
/// @notice The interface for the BeaconRegistry
interface IBeaconRegistry {
    /* EVENTS */

    /// @notice Event emitted when a beacon is registered
    /// @param beacon The registered beacon
    /// @param data The data of the beacon at the time of registration
    event BeaconRegistered(IBeacon beacon, uint256 data);

    /// @notice Event emitted when a beacon is unregistered
    /// @param beacon The unregistered beacon
    /// @param data The data of the beacon at the time of unregistration
    event BeaconUnregistered(IBeacon beacon, uint256 data);

    /* FUNCTIONS */

    /// @notice Registers a beacon
    /// @param beacon The beacon to register
    function registerBeacon(IBeacon beacon) external;

    /// @notice Unregisters a beacon
    /// @param beacon The beacon to remove from the registry
    function unregisterBeacon(IBeacon beacon) external;

    /// @notice Checks if a beacon is registered
    /// @param beacon The beacon to check
    /// @return isRegistered Whether the beacon is registered
    function isBeaconRegistered(IBeacon beacon) external view returns (bool isRegistered);
}
