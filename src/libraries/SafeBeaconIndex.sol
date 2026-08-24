// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import "./Constants.sol";
import "./Errors.sol";

library SafeBeaconIndex {
    using SafeCastLib for uint256;

    function read(IBeacon beacon) internal view returns (uint128 index) {
        try beacon.indexWithTimestamp() returns (uint256 rawIndex, uint256 updatedAt) {
            // Check: beacon is not outdated.
            if (updatedAt > block.timestamp || block.timestamp - updatedAt > LATENCY) revert StaleBeaconIndex();

            // Check: index is within the range.
            if (rawIndex < MIN_INDEX_X96 || rawIndex > MAX_INDEX_X96) revert PriceOutsideRange();

            return rawIndex.toUint128();
        } catch {
            revert BeaconMissesIndexWithTimestamp();
        }
    }
}
