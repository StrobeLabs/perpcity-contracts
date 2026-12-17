// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Perp} from "../src/Perp.sol";
import {PerpProxyHelpers} from "./PerpProxyHelpers.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";

/// @notice Deploys the Perp implementation that adds recoverUsdc, for upgrading the v0.2.2-upgradeable Arbitrum markets.
/// @dev Must link the PerpLogic library behind the live implementation, so recoverUsdc is the only logic change. Forge
/// reuses the libraries already at their CREATE2 addresses while their bytecode is unchanged; otherwise it would deploy
/// new ones and the link check reverts. Run `forge script script/DeployPerpImplementation.s.sol --ffi --rpc-url
/// arbitrum`, then add --broadcast --verify.
/// The markets' owner then calls upgradeToAndCall(implementation, abi.encodeCall(Perp.recoverUsdc, ())) on each market.
contract DeployPerpImplementation is PerpProxyHelpers {
    address internal constant PERP_LOGIC = 0x1B65e98D49629AA15080c2e3617f0eA3C8668Da4;

    /// @return implementation The deployed implementation.
    function run() public returns (Perp implementation) {
        require(block.chainid == 42161, "constants target arbitrum");
        _checkStorageLayout();
        vm.startBroadcast();
        implementation = new Perp();
        vm.stopBroadcast();
        string memory perpLogic = vm.replace(vm.toLowercase(vm.toString(PERP_LOGIC)), "0x", "");
        require(
            vm.indexOf(vm.toString(address(implementation).code), perpLogic) != type(uint256).max,
            "PerpLogic not linked"
        );
        require(implementation.proxiableUUID() == ERC1967Utils.IMPLEMENTATION_SLOT, "not a UUPS implementation");
    }
}
