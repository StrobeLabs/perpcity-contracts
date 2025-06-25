// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.26;

import { Script, console2 } from "forge-std/Script.sol";
import { BeaconRegistry } from "../src/BeaconRegistry.sol";

contract DeployBeaconRegistry is Script {
    BeaconRegistry public registry;

    function run() public {
        vm.startBroadcast();

        registry = new BeaconRegistry();

        console2.log("BeaconRegistry: ", address(registry));

        vm.stopBroadcast();
    }
}
