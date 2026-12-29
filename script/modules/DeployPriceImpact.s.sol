// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { PriceImpact } from "./../../src/modules/PriceImpact.sol";
import { BaseScript } from "./../BaseScript.sol";

/// @notice Deploys a PriceImpact module owned by OWNER.
contract DeployPriceImpact is BaseScript {
    /// @notice Deploys the module with the given parameters.
    function run(uint256 priceImpactBound) public broadcast returns (PriceImpact priceImpact) {
        priceImpact = new PriceImpact(OWNER, priceImpactBound);
    }
}
