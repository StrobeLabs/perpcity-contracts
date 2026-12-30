// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";
import {DirectionalPriceImpact} from "../src/modules/DirectionalPriceImpact.sol";

/// @title DeployDirectionalPriceImpact
/// @notice Deploys a bounded convergence module for a governed per-market swap.
/// @dev The market governor change is intentionally separate: it must be
///      scheduled and executed by each market's timelock after this deployment.
contract DeployDirectionalPriceImpact is Script {
    function run() external returns (DirectionalPriceImpact module) {
        address owner = vm.envAddress("OWNER");
        uint256 adverseBound = vm.envUint("DIRECTIONAL_ADVERSE_BOUND");
        uint256 convergenceBound = vm.envUint("DIRECTIONAL_CONVERGENCE_BOUND");

        vm.startBroadcast();
        module = new DirectionalPriceImpact(owner, adverseBound, convergenceBound);
        vm.stopBroadcast();

        console2.log("directionalPriceImpact", address(module));
        console2.log("adverseBound", adverseBound);
        console2.log("convergenceBound", convergenceBound);
    }
}
