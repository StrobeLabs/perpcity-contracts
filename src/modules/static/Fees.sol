// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerpManager} from "../../interfaces/IPerpManager.sol";
import {IFees} from "../../interfaces/modules/IFees.sol";
import {ACCOUNTING_TOKEN_SUPPLY, POOL_MANAGER, SCALE_1E6, UINT_Q96} from "../../libraries/Constants.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

/// @title Fees
/// @notice A basic implementation of a fees module
contract Fees is IFees {
    using FixedPointMathLib for *;
    using SafeCastLib for *;

    /* CONSTANTS */

    /// @notice The creator fee, equivalent to 0.01%
    uint24 public constant CREATOR_FEE = 0.0001e6;
    /// @notice The insurance fee, equivalent to 0.1%
    uint24 public constant INSURANCE_FEE = 0.001e6;
    /// @notice The liquidity provider fee, equivalent to 1%
    uint24 public constant LP_FEE = 0.01e6;
    /// @notice The liquidation fee, equivalent to 1%
    uint24 public constant LIQUIDATION_FEE = 0.01e6;

    /// @notice The target utilization ratio for the perp, equivalent to 70%
    uint24 public constant TARGET_UTILIZATION = 0.7e6;
    /// @notice The rate of fee growth with respect to utilization growth before the target utilization
    uint24 public constant SLOPE_BEFORE_TARGET = 0.001e6;
    /// @notice The rate of fee growth with respect to utilization growth after the target utilization
    uint24 public constant SLOPE_AFTER_TARGET = 0.05e6;
    /// @notice A constant term to ensure both curves meet at the target utilization
    uint24 public constant INTERCEPT = 0.0343e6;

    /* IMMUTABLES */

    /// @notice The address of the PerpManager contract
    address public immutable PERP_MANAGER;

    /* CONSTRUCTOR */

    /// @notice Instantiates the Fees contract
    /// @param perpManager The address of the PerpManager contract
    constructor(address perpManager) {
        PERP_MANAGER = perpManager;
    }

    /* FUNCTIONS */

    /// @inheritdoc IFees
    function fees(IPerpManager.PerpConfig calldata) external view returns (uint24, uint24, uint24) {
        return (CREATOR_FEE, INSURANCE_FEE, LP_FEE);
    }

    /// @inheritdoc IFees
    function utilizationFee(PoolKey calldata key) external view returns (uint24) {
        (uint128 longOI, uint128 shortOI) = IPerpManager(PERP_MANAGER).takerOpenInterest(key.toId());

        // calculate current token amounts in the pool based on how many are left from the original supply
        uint256 perpBalance = ACCOUNTING_TOKEN_SUPPLY - POOL_MANAGER.balanceOf(PERP_MANAGER, key.currency0.toId());
        uint256 usdBalance = ACCOUNTING_TOKEN_SUPPLY - POOL_MANAGER.balanceOf(PERP_MANAGER, key.currency1.toId());

        // The pool must sell the value of all long OI if all longs closed, so it must hold this much usd inventory
        // we estimate this value by multiplying the long OI by the current price
        (uint160 sqrtPriceX96,,,) = StateLibrary.getSlot0(POOL_MANAGER, key.toId());
        uint256 priceX96 = sqrtPriceX96.fullMulDiv(sqrtPriceX96, UINT_Q96);
        uint256 longOpenInterestUsdValue = longOI.fullMulDiv(priceX96, UINT_Q96);

        // long utilization ratio = long OI usd value / usd inventory
        uint256 longUtilization = usdBalance > 0 ? longOpenInterestUsdValue.fullMulDiv(SCALE_1E6, usdBalance) : 0;
        // short utilization ratio = short OI in perps / perp inventory
        uint256 shortUtilization = perpBalance > 0 ? shortOI.fullMulDiv(SCALE_1E6, perpBalance) : 0;

        uint256 utilization = FixedPointMathLib.max(longUtilization, shortUtilization);
        if (utilization > SCALE_1E6) utilization = SCALE_1E6;

        // If utilization is less than target, use smaller slope; otherwise, use steeper slope
        if (utilization < TARGET_UTILIZATION) return utilization.mulDiv(SLOPE_BEFORE_TARGET, SCALE_1E6).toUint24();
        else return (utilization.mulDiv(SLOPE_AFTER_TARGET, SCALE_1E6) - INTERCEPT).toUint24();
    }

    /// @inheritdoc IFees
    function liquidationFee(IPerpManager.PerpConfig calldata) external pure returns (uint24) {
        return LIQUIDATION_FEE;
    }
}
