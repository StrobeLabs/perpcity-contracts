// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Script} from "forge-std/Script.sol";

/// @dev Shared broadcaster selection and transaction recording for deployment scripts.
abstract contract BaseScript is Script {
    string public constant TEST_MNEMONIC = "test test test test test test test test test test test junk";

    address public immutable broadcaster;

    modifier broadcast() {
        vm.startBroadcast(broadcaster);
        _;
        vm.stopBroadcast();
    }

    /// @dev ETH_FROM selects an external signer; otherwise remember the first key from MNEMONIC or the test mnemonic.
    constructor() {
        address from = vm.envOr("ETH_FROM", address(0));
        if (from != address(0)) {
            broadcaster = from;
        } else {
            string memory mnemonic = vm.envOr("MNEMONIC", TEST_MNEMONIC);
            (broadcaster,) = deriveRememberKey(mnemonic, 0);
        }
    }
}
