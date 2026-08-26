// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import "./Constants.sol";
import "./Errors.sol";

library SafeBeaconIndex {
    using SafeCastLib for uint256;

    function read(IBeacon beacon) internal view returns (uint128 index) {
        try beacon.index() returns (uint256 rawIndex, uint256 updatedAt) {
            if (updatedAt > block.timestamp || block.timestamp - updatedAt > LATENCY) revert StaleBeaconIndex();
            if (rawIndex < MIN_INDEX_X96 || rawIndex > MAX_INDEX_X96) revert PriceOutsideRange();
            return rawIndex.toUint128();
        } catch {
            revert BeaconIndexUnreadable();
        }
    }
}
