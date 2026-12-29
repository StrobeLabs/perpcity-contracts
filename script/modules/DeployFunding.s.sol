// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { Funding } from "./../../src/modules/Funding.sol";
import { BaseScript } from "./../BaseScript.sol";

/// @notice Deploys a Funding module owned by OWNER.
contract DeployFunding is BaseScript {
    /// @notice Deploys the module with the given parameters.
    function run(
        uint256 maxFundingPerDayPercent,
        uint256 fundingRateMultiplier
    )
        public
        broadcast
        returns (Funding funding)
    {
        funding = new Funding(OWNER, maxFundingPerDayPercent, fundingRateMultiplier);
    }
}
