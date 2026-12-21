// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

// Console output is intentional in deployment scripts.
/* solhint-disable no-console */

import { console2 } from "forge-std/console2.sol";
import { Fees } from "./../src/modules/Fees.sol";
import { BaseScript } from "./BaseScript.sol";

/// @notice Deploys Fees modules that charge a flat LP fee. A market selects one at creation (FEES_MODULE in
/// DeployPerpProxy) or through its governor.
/// @dev Deployed the perpcity-deployments "Other modules" Fees (0.25% flat LP fee) and Fees (0.50% flat LP fee) on
/// Arbitrum One and Arbitrum Sepolia (StrobeLabs/perpcity-deployments#7, broadcasts other-modules/flat-fees-*.json).
contract DeployFlatFees is BaseScript {
    address public immutable OWNER = vm.envAddress("OWNER");

    // E6-scaled unless noted. All but the LP fee match script/Deploy.s.sol.
    uint24 internal constant CREATOR_FEE = 100;
    uint24 internal constant INSURANCE_FEE = 1000;
    uint24 internal constant LIQ_FEE = 5000;
    uint256 internal constant TARGET_UTILIZATION = 0.8e18;
    uint256 internal constant SLOPE_BEFORE_TARGET = 0.00125e18;
    uint256 internal constant SLOPE_AFTER_TARGET = 0.45e18;

    // Equal start and target fees remove the liquidity decay; the decay must be nonzero but no longer affects the
    // fee. A zero volatility scaler and a 1x multiplier turn off the volatility add-on.
    uint128 internal constant LP_LIQUIDITY_DECAY = 15_000_000;
    uint24 internal constant LP_VOLATILITY_SCALER = 0;
    uint24 internal constant LP_MAX_FEE_MULTIPLIER = 1_000_000;

    /// @notice Deploys the 0.25% and 0.50% flat LP fee modules.
    /// @dev With the protocol fee budgeted at MAX_PROTOCOL_FEE, the worst-case swap fees are 1.36% and 1.61%
    /// (TRUST_ASSUMPTIONS.md section 2.4).
    /// @return lpFee25Bps The module charging a flat 0.25% LP fee.
    /// @return lpFee50Bps The module charging a flat 0.50% LP fee.
    function run() public broadcast returns (Fees lpFee25Bps, Fees lpFee50Bps) {
        lpFee25Bps = _deploy(2500);
        lpFee50Bps = _deploy(5000);

        console2.log("feesFlatLp25Bps", address(lpFee25Bps));
        console2.log("feesFlatLp50Bps", address(lpFee50Bps));
    }

    function _deploy(uint24 lpFee) internal returns (Fees) {
        return new Fees(
            OWNER,
            CREATOR_FEE,
            INSURANCE_FEE,
            Fees.LpFeeConfig({
                startFee: lpFee,
                targetFee: lpFee,
                liquidityDecay: LP_LIQUIDITY_DECAY,
                volatilityScaler: LP_VOLATILITY_SCALER,
                maxFeeMultiplier: LP_MAX_FEE_MULTIPLIER
            }),
            TARGET_UTILIZATION,
            SLOPE_BEFORE_TARGET,
            SLOPE_AFTER_TARGET,
            LIQ_FEE
        );
    }
}
