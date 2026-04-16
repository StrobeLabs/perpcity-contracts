// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Ownable} from "@solady/src/auth/Ownable.sol";
import {IModuleRegistry} from "./interfaces/IModuleRegistry.sol";

contract ModuleRegistry is IModuleRegistry, Ownable {
    mapping(Module => mapping(address => bool)) public modules;

    constructor(address owner) {
        _initializeOwner(owner);
    }

    function registerModule(Module moduleType, address module) external onlyOwner {
        modules[moduleType][module] = true;
        emit ModuleRegistered(moduleType, module);
    }
}
