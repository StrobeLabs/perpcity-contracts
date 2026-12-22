// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

// Console output is intentional in deployment scripts.
/* solhint-disable no-console */

import { console2 } from "forge-std/console2.sol";
import { PriceImpact } from "./../src/modules/PriceImpact.sol";
import { BaseScript } from "./BaseScript.sol";

/// @notice Deploys PriceImpact modules with price bounds other than the default 2%. A market selects one at creation
/// (PRICE_IMPACT_MODULE in DeployPerpProxy) or through its governor.
/// @dev Markets share these modules, so setPriceImpactBound would change the bound of every market on a tier at once.
/// To change one market's bound, swap its module for another tier.
contract DeployPriceImpacts is BaseScript {
    address public immutable OWNER = vm.envAddress("OWNER");

    /// @notice Deploys the 1%, 2.5%, 3%, 4%, 6% and 8% modules.
    /// @dev Bounds are WAD-scaled. A wider bound needs a higher taker liquidation ratio. With the default Fees module,
    /// the 6% and 8% tiers need more than the default 10x MarginRatios module's 7%, and the 4% tier leaves it a buffer
    /// of only about 0.6% (TRUST_ASSUMPTIONS.md section 2.1).
    /// @return bound100Bps The module bounding swap prices to 1% around the mark.
    /// @return bound250Bps The module bounding swap prices to 2.5% around the mark.
    /// @return bound300Bps The module bounding swap prices to 3% around the mark.
    /// @return bound400Bps The module bounding swap prices to 4% around the mark.
    /// @return bound600Bps The module bounding swap prices to 6% around the mark.
    /// @return bound800Bps The module bounding swap prices to 8% around the mark.
    function run()
        public
        broadcast
        returns (
            PriceImpact bound100Bps,
            PriceImpact bound250Bps,
            PriceImpact bound300Bps,
            PriceImpact bound400Bps,
            PriceImpact bound600Bps,
            PriceImpact bound800Bps
        )
    {
        bound100Bps = new PriceImpact(OWNER, 0.01e18);
        bound250Bps = new PriceImpact(OWNER, 0.025e18);
        bound300Bps = new PriceImpact(OWNER, 0.03e18);
        bound400Bps = new PriceImpact(OWNER, 0.04e18);
        bound600Bps = new PriceImpact(OWNER, 0.06e18);
        bound800Bps = new PriceImpact(OWNER, 0.08e18);

        console2.log("priceImpact100Bps", address(bound100Bps));
        console2.log("priceImpact250Bps", address(bound250Bps));
        console2.log("priceImpact300Bps", address(bound300Bps));
        console2.log("priceImpact400Bps", address(bound400Bps));
        console2.log("priceImpact600Bps", address(bound600Bps));
        console2.log("priceImpact800Bps", address(bound800Bps));
    }
}
