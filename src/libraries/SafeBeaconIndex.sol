// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";
import {SafeCastLib} from "solady/src/utils/SafeCastLib.sol";

import {MAX_INDEX_X96, MIN_INDEX_X96} from "./Constants.sol";
import {Errors} from "./Errors.sol";

/// @title SafeBeaconIndex
/// @notice Reads a fresh, in-range index observation from a market beacon.
library SafeBeaconIndex {
    using SafeCastLib for uint256;

    /// @dev Reads a beacon index and rejects unreadable, stale, future-dated, or out-of-range observations.
    /// @param beacon The index oracle to read.
    /// @param latency The maximum observation age in seconds.
    /// @return index The validated index, scaled by 2^96.
    function read(IBeacon beacon, uint256 latency) internal view returns (uint128 index) {
        (bool success, bytes memory data) = address(beacon).staticcall(abi.encodeCall(IBeacon.index, ()));

        // Check: the call succeeds with valid return data.
        require(success && data.length >= 64, Errors.BeaconIndexUnreadable());

        (uint256 rawIndex, uint256 updatedAt) = abi.decode(data, (uint256, uint256));

        // Check: the index value is updated within acceptable period.
        require(updatedAt <= block.timestamp && block.timestamp - updatedAt <= latency, Errors.StaleBeaconIndex());

        require(rawIndex >= MIN_INDEX_X96 && rawIndex <= MAX_INDEX_X96, Errors.PriceOutsideRange());

        return rawIndex.toUint128();
    }
}
