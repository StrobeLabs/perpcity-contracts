// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.26;

import {BeaconRegistry} from "../src/BeaconRegistry.sol";
import {Script, console2} from "forge-std/Script.sol";

contract DeployBeaconRegistry is Script {
    BeaconRegistry public registry;

    address public constant OWNER = 0x91e8a9D429d6F46bdC0F715441B018680EAC92B1; // replace with owner address

    function run() public {
        vm.startBroadcast();

        registry = new BeaconRegistry(OWNER);

        console2.log("BeaconRegistry: ", address(registry));

        vm.stopBroadcast();
    }
}
