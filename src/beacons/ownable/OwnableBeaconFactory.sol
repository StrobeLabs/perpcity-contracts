// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.26;

import {OwnableBeacon} from "./OwnableBeacon.sol";

contract OwnableBeaconFactory {
    function createBeacon(
        address owner,
        uint256 initialData,
        uint32 initialCardinalityNext
    )
        external
        returns (address)
    {
        address beacon = address(new OwnableBeacon(owner, initialData, initialCardinalityNext));
        return beacon;
    }
}
