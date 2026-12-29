// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { MarginRatios } from "./../../src/modules/MarginRatios.sol";
import { BaseScript } from "./../BaseScript.sol";

/// @notice Deploys a MarginRatios module owned by OWNER.
contract DeployMarginRatios is BaseScript {
    /// @notice Deploys the module with the given parameters.
    function run(
        uint48 updateDelay,
        MarginRatios.Ratios memory makerRatios,
        MarginRatios.Ratios memory takerRatios
    )
        public
        broadcast
        returns (MarginRatios marginRatios)
    {
        marginRatios = new MarginRatios(OWNER, updateDelay, makerRatios, takerRatios);
    }
}
