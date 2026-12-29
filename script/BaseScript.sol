// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { Script } from "forge-std/Script.sol";

/// @dev Records transactions using Foundry's selected broadcaster.
abstract contract BaseScript is Script {
    /// @notice The owner given to the deployed contracts, read from the environment.
    address public immutable OWNER = vm.envAddress("OWNER");

    modifier broadcast() {
        vm.startBroadcast();
        _;
        vm.stopBroadcast();
    }
}
