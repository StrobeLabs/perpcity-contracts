// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.26;

import { IBeacon } from "./interfaces/IBeacon.sol";

contract BeaconRegistry {
    mapping(address => bool) public beacons;

    function registerBeacon(address beacon) external {
        beacons[beacon] = true;
    }
}
