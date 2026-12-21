// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

// Console output is intentional in deployment scripts.
/* solhint-disable no-console */

import { console2 } from "forge-std/console2.sol";
import { Fees } from "./../src/modules/Fees.sol";
import { BaseScript } from "./BaseScript.sol";

/// @notice Deploys Fees modules that charge a flat base LP fee, which a volatility add-on can at most double. A market
/// selects one at creation (FEES_MODULE in DeployPerpProxy) or through its governor.
/// @dev Deployed the perpcity-deployments "Other modules" Fees (0.25% LP fee, up to 0.50% when volatile) and Fees
/// (0.50% LP fee, up to 1.00% when volatile) on Arbitrum One and Arbitrum Sepolia (StrobeLabs/perpcity-deployments#8,
/// broadcasts other-modules/volatility-fees-*.json).
contract DeployVolatilityFees is BaseScript {
    address public immutable OWNER = vm.envAddress("OWNER");

    // E6-scaled unless noted. The creator fee matches script/Deploy.s.sol.
    uint24 internal constant CREATOR_FEE = 100;
    uint24 internal constant LIQ_FEE = 10_000;

    // Without an insurance fee, insurance builds only from the utilization reserve and donations; any larger
    // shortfall is socialised as bad debt (TRUST_ASSUMPTIONS.md section 4.3).
    uint24 internal constant INSURANCE_FEE = 0;

    // Utilization curve, WAD-scaled per day: 0.032% at the 80% kink. Each module sets its own slope above the kink.
    uint256 internal constant TARGET_UTILIZATION = 0.8e18;
    uint256 internal constant SLOPE_BEFORE_TARGET = 0.0004e18;

    // Equal start and target fees remove the liquidity decay; the decay must be nonzero but no longer affects the
    // fee. The largest volatility scaler with a 2x multiplier doubles the fee once the pool is about 1.2% (0.25%
    // module) or 1.7% (0.50% module) away from its EMA.
    uint128 internal constant LP_LIQUIDITY_DECAY = 15_000_000;
    uint24 internal constant LP_VOLATILITY_SCALER = type(uint24).max;
    uint24 internal constant LP_MAX_FEE_MULTIPLIER = 2_000_000;

    /// @notice Deploys the 0.25% and 0.50% base LP fee modules.
    /// @dev With the protocol fee budgeted at MAX_PROTOCOL_FEE, the worst-case swap fees are 1.51% and 2.01%. With
    /// the 1% liquidation fee, the 0.50% module needs a taker backstop ratio of about 4.3%, above the default 10x
    /// MarginRatios module's 4% (TRUST_ASSUMPTIONS.md sections 2.2 and 2.4).
    /// @return lpFee25Bps The module charging a 0.25% base LP fee, up to 1.5% a day in utilization fees.
    /// @return lpFee50Bps The module charging a 0.50% base LP fee, up to 3% a day in utilization fees.
    function run() public broadcast returns (Fees lpFee25Bps, Fees lpFee50Bps) {
        lpFee25Bps = _deploy(2500, 0.0734e18);
        lpFee50Bps = _deploy(5000, 0.1484e18);

        console2.log("feesVolatilityLp25Bps", address(lpFee25Bps));
        console2.log("feesVolatilityLp50Bps", address(lpFee50Bps));
    }

    function _deploy(uint24 lpFee, uint256 slopeAfterTarget) internal returns (Fees) {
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
            slopeAfterTarget,
            LIQ_FEE
        );
    }
}
