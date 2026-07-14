// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IFees} from "../../src/interfaces/modules/IFees.sol";
import {PricePair} from "../../src/libraries/Structs.sol";

/// @title Fees
/// @notice A basic implementation of a fees module.
contract Fees is IFees {
    /// @notice The creator fee, equivalent to 0.01%
    uint24 public constant CREATOR_FEE = 0.0001e6;
    /// @notice The insurance fee, equivalent to 0.1%
    uint24 public constant INSURANCE_FEE = 0.001e6;
    /// @notice The liquidity provider fee, equivalent to 1%
    uint24 public constant LP_FEE = 0.01e6;
    /// @notice The utilization fee charged per day, equivalent to 1% and expressed with 18 decimals
    uint64 public constant UTIL_FEE_PER_DAY = 0.01e18;
    /// @notice The liquidation fee, equivalent to 1%
    uint24 public constant LIQ_FEE = 0.01e6;

    /// @inheritdoc IFees
    function fees(uint128, PricePair memory, PricePair memory) external pure returns (uint24, uint24, uint24) {
        return (CREATOR_FEE, INSURANCE_FEE, LP_FEE);
    }

    /// @inheritdoc IFees
    function utilFees(uint256, uint256) external pure returns (uint64 longFee, uint64 shortFee) {
        return (UTIL_FEE_PER_DAY, UTIL_FEE_PER_DAY);
    }

    /// @inheritdoc IFees
    function liqFee() external pure returns (uint24) {
        return LIQ_FEE;
    }
}
