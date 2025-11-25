// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {PoolManagerBytecode} from "./PoolManagerBytecode.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Test} from "forge-std/Test.sol";

contract DeployPoolManager is PoolManagerBytecode, Test {
    IPoolManager constant BASE_SEPOLIA_POOL_MANAGER = IPoolManager(0x05E73354cFDd6745C338b50BcFDfA3Aa6fA03408);

    function deployPoolManager() public returns (IPoolManager) {
        vm.etch(address(BASE_SEPOLIA_POOL_MANAGER), BASE_SEPOLIA_POOL_MANAGER_BYTECODE);
        return BASE_SEPOLIA_POOL_MANAGER;
    }
}
