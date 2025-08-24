// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.26;

import {OwnableBeaconFactory} from "../src/beacons/ownable/OwnableBeaconFactory.sol";
import {Script, console2} from "forge-std/Script.sol";

contract DeployTestnetBeaconFactory is Script {
    OwnableBeaconFactory public factory;

    function run() public {
        vm.startBroadcast();

        factory = new OwnableBeaconFactory();

        console2.log("OwnableBeaconFactory: ", address(factory));

        vm.stopBroadcast();
    }
}
