// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

// Console output is intentional in deployment scripts.
/* solhint-disable no-console */

import { console2 } from "forge-std/console2.sol";
import { MarginRatios } from "./../src/modules/MarginRatios.sol";
import { BaseScript } from "./BaseScript.sol";

/// @notice Deploys MarginRatios modules that cap taker leverage below the default 10x. A market selects one at
/// creation (MARGIN_RATIOS_MODULE in DeployPerpProxy) or through its governor.
/// @dev Deployed the perpcity-deployments "Other modules" MarginRatios (5x, 3x and 2x leverage cap) on Arbitrum One
/// and Arbitrum Sepolia (StrobeLabs/perpcity-deployments#6, broadcasts other-modules/margin-ratios-*.json).
contract DeployMarginRatios is BaseScript {
    address public immutable OWNER = vm.envAddress("OWNER");

    // Matches script/Deploy.s.sol. Must not exceed the market governor's timelock delay (TRUST_ASSUMPTIONS.md 1).
    uint48 internal constant UPDATE_DELAY = 2 days;

    // Maker ratios, E6-scaled. Matches script/Deploy.s.sol.
    uint24 internal constant MAKER_INIT_RATIO = 1_000_000;
    uint24 internal constant MAKER_LIQ_RATIO = 900_000;
    uint24 internal constant MAKER_BACKSTOP_RATIO = 800_000;

    /// @notice Deploys the 5x, 3x, and 2x modules.
    /// @dev Taker ratios are E6-scaled; max leverage is 1e6 / init. Each tier keeps the default 10x module's shape
    /// (liq = 70% and backstop = 40% of init, rounded up), so every tier stays above that module's liquidation and
    /// backstop ratios and its liquidation buffer (TRUST_ASSUMPTIONS.md sections 2.1, 2.2, and 2.5).
    /// @return fiveX The module capping taker leverage at 5x.
    /// @return threeX The module capping taker leverage at 3x.
    /// @return twoX The module capping taker leverage at 2x.
    function run() public broadcast returns (MarginRatios fiveX, MarginRatios threeX, MarginRatios twoX) {
        fiveX = _deploy(MarginRatios.Ratios({ init: 200_000, liq: 140_000, backstop: 80_000 }));
        threeX = _deploy(MarginRatios.Ratios({ init: 333_334, liq: 233_334, backstop: 133_334 }));
        twoX = _deploy(MarginRatios.Ratios({ init: 500_000, liq: 350_000, backstop: 200_000 }));

        console2.log("marginRatios5x", address(fiveX));
        console2.log("marginRatios3x", address(threeX));
        console2.log("marginRatios2x", address(twoX));
    }

    function _deploy(MarginRatios.Ratios memory takerRatios) internal returns (MarginRatios) {
        return new MarginRatios(
            OWNER,
            UPDATE_DELAY,
            MarginRatios.Ratios({ init: MAKER_INIT_RATIO, liq: MAKER_LIQ_RATIO, backstop: MAKER_BACKSTOP_RATIO }),
            takerRatios
        );
    }
}
