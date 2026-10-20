// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Defaults} from "./Defaults.sol";
import {Fees as DynamicFees} from "src/modules/Fees.sol";
import {PricePair} from "src/libraries/Structs.sol";

abstract contract FeesTestBase is Defaults {
    DynamicFees internal fees;

    function setUp() public {
        createUsers();
        fees = _deployFees();
    }

    function _deployFees() internal returns (DynamicFees deployed) {
        deployed = new DynamicFees(
            address(this),
            C_FEE,
            INS_FEE,
            DynamicFees.LpFeeConfig(START_FEE, TARGET_FEE, LIQUIDITY_DECAY, VOLATILITY_SCALER, MAX_FEE_MULTIPLIER),
            TARGET_UTILIZATION,
            SLOPE_BEFORE_TARGET,
            SLOPE_AFTER_TARGET,
            0.01e6
        );
    }

    function _lpFee(uint128 liquidity, uint128 spot, uint128 ema) internal view returns (uint24 lpFee) {
        (,, lpFee) = fees.fees(liquidity, PricePair(spot, 0), PricePair(ema, 0));
    }

    function _utilFees(uint256 longUtilization, uint256 shortUtilization)
        internal
        view
        returns (uint64 longFee, uint64 shortFee)
    {
        return fees.utilFees(longUtilization, shortUtilization);
    }
}
