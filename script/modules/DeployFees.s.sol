// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { Fees } from "./../../src/modules/Fees.sol";
import { BaseScript } from "./../BaseScript.sol";

/// @notice Deploys a Fees module owned by OWNER.
contract DeployFees is BaseScript {
    /// @notice Deploys the module with the given parameters.
    function run(
        uint24 cFee,
        uint24 insFee,
        Fees.LpFeeConfig memory lpFeeConfig,
        uint256 targetUtilization,
        uint256 slopeBeforeTarget,
        uint256 slopeAfterTarget,
        uint24 liqFee
    )
        public
        broadcast
        returns (Fees fees)
    {
        fees = new Fees(
            OWNER, cFee, insFee, lpFeeConfig, targetUtilization, slopeBeforeTarget, slopeAfterTarget, liqFee
        );
    }
}
