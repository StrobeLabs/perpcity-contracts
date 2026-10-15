// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";

import {Perp} from "../src/Perp.sol";
import {BaseScript} from "./BaseScript.sol";

abstract contract PerpProxyHelpers is BaseScript {
    /// @dev Checks current source against the deployed snapshot; see README.md for maintenance and check limitations.
    function _checkStorageLayout() internal {
        string[] memory command = new string[](2);
        command[0] = "node";
        command[1] = "script/javascript/check-storage-layout.js";
        require(keccak256(vm.ffi(command)) == keccak256(hex"01"), "storage layout check failed");
    }

    /// @dev Deploys a locked implementation from the current source.
    function _deployImplementation() internal returns (address) {
        return address(new Perp());
    }

    function _upgrade(address proxy, address implementation, bytes memory data) internal {
        require(proxy.code.length != 0, "proxy not deployed");
        require(_implementation(proxy) != address(0), "not an ERC-1967 proxy");
        Perp(proxy).upgradeToAndCall(implementation, data);
        require(_implementation(proxy) == implementation, "unexpected implementation");
    }

    function _implementation(address proxy) internal view returns (address) {
        return address(uint160(uint256(vm.load(proxy, ERC1967Utils.IMPLEMENTATION_SLOT))));
    }
}
