// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { Script } from "forge-std/Script.sol";

/// @dev Records transactions using Foundry's selected broadcaster.
abstract contract BaseScript is Script {
    modifier broadcast() {
        vm.startBroadcast();
        _;
        vm.stopBroadcast();
    }
}
