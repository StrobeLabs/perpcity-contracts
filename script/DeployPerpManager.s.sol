// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {PerpManager} from "../src/PerpManager.sol";
import {Script, console2} from "forge-std/Script.sol";

contract DeployPerpManager is Script {
    address public immutable OWNER = vm.envAddress("OWNER");

    function run() public {
        vm.startBroadcast();

        PerpManager perpManager = new PerpManager(OWNER);
        console2.log("PerpManager: ", address(perpManager));

        vm.stopBroadcast();
    }
}
