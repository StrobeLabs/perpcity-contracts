// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Script} from "forge-std/Script.sol";
import {Perp} from "../src/Perp.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";

/// @dev Upgrade scripts require --ffi and a reference layout for the currently deployed implementation.
/// PERP_REFERENCE_LAYOUT defaults to the first UUPS version's snapshot. Before later upgrades, save the current
/// implementation's layout with `forge inspect src/Perp.sol:Perp storage-layout --json` and use it as the reference.
/// Compiler layout checks do not validate manually assigned storage namespaces or changes to economic semantics.
abstract contract PerpProxyHelpers is Script {
    function _checkStorageLayout() internal {
        string[] memory command = new string[](3);
        command[0] = "python3";
        command[1] = "script/check-storage-layout.py";
        command[2] = vm.envOr("PERP_REFERENCE_LAYOUT", string("script/storage-layout/Perp.json"));
        require(keccak256(vm.ffi(command)) == keccak256(hex"01"), "storage layout check failed");
    }

    function _schedule(address proxy, address implementation, bytes memory data) internal {
        require(proxy.code.length != 0, "proxy not deployed");
        require(_implementation(proxy) != address(0), "not an ERC1967 proxy");
        require(!Perp(proxy).abdicated(UUPSUpgradeable.upgradeToAndCall.selector), "upgrades abdicated");
        Perp(proxy).submit(abi.encodeCall(UUPSUpgradeable.upgradeToAndCall, (implementation, data)));
    }

    function _implementation(address proxy) internal view returns (address) {
        return address(uint160(uint256(vm.load(proxy, ERC1967Utils.IMPLEMENTATION_SLOT))));
    }
}
