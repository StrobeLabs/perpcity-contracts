// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Ownable} from "@solady/src/auth/Ownable.sol";
import {IModuleRegistry} from "./interfaces/IModuleRegistry.sol";

/// @dev OVERVIEW
/// This contract is a registry of modules approved by Perp City. It is informational only, and market creation in
/// PerpFactory is permissionless by design: perps may still be created with modules that are not registered here
/// (rd1-L-06). This registry is an advisory signal, not an enforced allowlist. Integrators and users MUST verify each
/// market's module set independently rather than assuming a factory-created market uses registered modules.
///
/// @dev REVOCATION
/// Approvals are not append-only. `unregisterModule` lets the owner revoke a module later found to be compromised,
/// obsolete, or unsafe, so consumers reading `modules()` stop treating it as approved (rd2-M-04).

contract ModuleRegistry is IModuleRegistry, Ownable {
    mapping(Module => mapping(address => bool)) public modules;

    constructor(address owner) {
        _initializeOwner(owner);
    }

    function registerModule(Module moduleType, address module) external onlyOwner {
        modules[moduleType][module] = true;
        emit ModuleRegistered(moduleType, module);
    }

    function unregisterModule(Module moduleType, address module) external onlyOwner {
        modules[moduleType][module] = false;
        emit ModuleUnregistered(moduleType, module);
    }
}
