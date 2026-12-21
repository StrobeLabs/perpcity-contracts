// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

// Console output is intentional in deployment scripts.
/* solhint-disable no-console */

import { console2 } from "forge-std/console2.sol";
import { Funding } from "./../src/modules/Funding.sol";
import { BaseScript } from "./BaseScript.sol";

/// @notice Deploys the Funding module that retires markets: a zero cap clamps every rate to zero. A market's governor
/// installs it with setFundingModule to stop funding while utilization fees keep running and holders exit. The
/// Beaconator proposes that swap (RETIREMENT_ZERO_FUNDING_MODULE), and Legion parks a market's bots once its funding
/// module is this address (RETIRED_FUNDING_MODULE).
/// @dev The owner can raise the cap again, which would resume funding on every market using the module. Keep it with
/// the Safe.
contract DeployZeroFunding is BaseScript {
    address public immutable OWNER = vm.envAddress("OWNER");

    /// @notice Deploys the zero-funding module.
    /// @return zeroFunding Funding with a zero daily cap and a zero spread multiplier.
    function run() public broadcast returns (Funding zeroFunding) {
        zeroFunding = new Funding(OWNER, 0, 0);
        console2.log("zeroFunding", address(zeroFunding));
    }
}
