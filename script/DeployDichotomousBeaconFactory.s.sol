// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.26;

import {DichotomousBeaconFactory} from "../src/beacons/step/DichotomousBeaconFactory.sol";
import {Script, console2} from "forge-std/Script.sol";

contract DeployDichotomousBeaconFactory is Script {
    DichotomousBeaconFactory public factory;

    function run() public {
        vm.startBroadcast();

        factory = new DichotomousBeaconFactory();

        console2.log("DichotomousBeaconFactory: ", address(factory));

        vm.stopBroadcast();
    }
}
