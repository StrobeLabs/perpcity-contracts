// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Ownable} from "@solady/src/auth/Ownable.sol";
import {IModuleRegistry} from "./interfaces/IModuleRegistry.sol";

/// @dev OVERVIEW
/// This contract is a registry of modules approved by Perp City. It is informational only: perps may still be created
/// with modules that are not registered here.

contract ModuleRegistry is IModuleRegistry, Ownable {
    mapping(Module => mapping(address => bool)) public override modules;

    /*//////////////////////////////////////////////////////////////////////////
                                    CONSTRUCTOR
    //////////////////////////////////////////////////////////////////////////*/

    constructor(address owner) {
        _initializeOwner(owner);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                    REGISTRATION
    //////////////////////////////////////////////////////////////////////////*/

    function registerModule(Module moduleType, address module) external override onlyOwner {
        modules[moduleType][module] = true;
        emit ModuleRegistered(moduleType, module);
    }

    function unregisterModule(Module moduleType, address module) external override onlyOwner {
        modules[moduleType][module] = false;
        emit ModuleUnregistered(moduleType, module);
    }
}
