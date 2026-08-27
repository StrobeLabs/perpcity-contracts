// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import "./Constants.sol";
import "./Errors.sol";

library SafeBeaconIndex {
    using SafeCastLib for uint256;

    function read(IBeacon beacon, uint256 latency) internal view returns (uint128 index) {
        (bool success, bytes memory data) = address(beacon).staticcall(abi.encodeCall(IBeacon.index, ()));

        // Check: the call succeeds with valid return data.
        if (!success || data.length < 64) revert BeaconIndexUnreadable();

        (uint256 rawIndex, uint256 updatedAt) = abi.decode(data, (uint256, uint256));

        // Check: the index value is updated within acceptable period.
        if (updatedAt > block.timestamp || block.timestamp - updatedAt > latency) revert StaleBeaconIndex();

        if (rawIndex < MIN_INDEX_X96 || rawIndex > MAX_INDEX_X96) revert PriceOutsideRange();

        return rawIndex.toUint128();
    }
}
