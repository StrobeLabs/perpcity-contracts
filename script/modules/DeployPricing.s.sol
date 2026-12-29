// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { Pricing } from "./../../src/modules/Pricing.sol";
import { BaseScript } from "./../BaseScript.sol";

/// @notice Deploys a Pricing module owned by OWNER.
contract DeployPricing is BaseScript {
    /// @notice Deploys the module with the given parameters.
    function run(uint256 maxPremiumRatio) public broadcast returns (Pricing pricing) {
        pricing = new Pricing(OWNER, maxPremiumRatio);
    }
}
