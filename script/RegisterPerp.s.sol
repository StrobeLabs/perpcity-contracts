// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.26;
 
import {Script, console} from "forge-std/Script.sol";
import {PerpRegistry} from "../src/PerpRegistry.sol";

contract RegisterPerp is Script {
    address public constant OWNER = 0x0000000000000000000000000000000000000000;
    address public constant REGISTRY = 0x0000000000000000000000000000000000000000;
    address public constant PERP = 0x0000000000000000000000000000000000000000;
 
    function run() public {
        vm.startBroadcast(OWNER);
 
        PerpRegistry(REGISTRY).registerPerp(PERP);
 
        vm.stopBroadcast();
    }
}