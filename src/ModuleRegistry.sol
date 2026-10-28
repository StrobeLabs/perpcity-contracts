// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { Ownable } from "solady/src/auth/Ownable.sol";

import { IModuleRegistry } from "./interfaces/IModuleRegistry.sol";

/// @title ModuleRegistry
/// @notice See the documentation in {IModuleRegistry}.
contract ModuleRegistry is IModuleRegistry, Ownable {
    /// @inheritdoc IModuleRegistry
    mapping(Module => mapping(address => bool)) public override modules;

    /*//////////////////////////////////////////////////////////////////////////
                                    CONSTRUCTOR
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Initializes the module registry owner.
    /// @param owner The initial owner allowed to register and unregister modules.
    constructor(address owner) {
        _initializeOwner(owner);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                    REGISTRATION
    //////////////////////////////////////////////////////////////////////////*/

    /// @inheritdoc IModuleRegistry
    function registerModule(Module moduleType, address module) external override onlyOwner {
        modules[moduleType][module] = true;
        emit ModuleRegistered(moduleType, module);
    }

    /// @inheritdoc IModuleRegistry
    function unregisterModule(Module moduleType, address module) external override onlyOwner {
        modules[moduleType][module] = false;
        emit ModuleUnregistered(moduleType, module);
    }
}
