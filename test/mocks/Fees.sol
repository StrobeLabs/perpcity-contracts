// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IFees} from "../../src/interfaces/modules/IFees.sol";
import {PricePair} from "../../src/libraries/Structs.sol";
import {E6} from "../../src/libraries/Constants.sol";

/// @title Fees
/// @notice A basic implementation of a fees module.
contract Fees is IFees {
    /// @inheritdoc IFees
    /// @dev Equivalent to 0.01%.
    uint24 public constant cFee = 0.0001e6;
    /// @inheritdoc IFees
    /// @dev Equivalent to 0.1%.
    uint24 public constant insFee = 0.001e6;
    /// @inheritdoc IFees
    /// @dev Equivalent to 1%.
    uint24 public constant liqFee = 0.01e6;

    /// @inheritdoc IFees
    /// @dev Unused: this mock charges a flat utilization fee rather than evaluating a curve.
    uint256 public constant targetUtilization = 0;
    /// @inheritdoc IFees
    /// @dev Unused: see targetUtilization.
    uint256 public constant slopeBeforeTarget = 0;
    /// @inheritdoc IFees
    /// @dev Unused: see targetUtilization.
    uint256 public constant slopeAfterTarget = 0;

    /// @notice The liquidity provider fee, equivalent to 1%
    uint24 public constant LP_FEE = 0.01e6;
    /// @notice The utilization fee charged per day, equivalent to 1% and expressed with 18 decimals
    uint64 public constant UTIL_FEE_PER_DAY = 0.01e18;

    /// @inheritdoc IFees
    /// @dev Solidity has no struct constants, so this stays a function. The mock charges a flat LP fee: start
    ///      equals target, with no volatility scaling.
    function lpFeeConfig() external pure returns (uint24, uint24, uint128, uint24, uint24) {
        return (LP_FEE, LP_FEE, 1, 0, E6);
    }

    /// @inheritdoc IFees
    function fees(uint128, PricePair memory, PricePair memory) external pure returns (uint24, uint24, uint24) {
        return (cFee, insFee, LP_FEE);
    }

    /// @inheritdoc IFees
    function utilFees(uint256, uint256) external pure returns (uint64 longFee, uint64 shortFee) {
        return (UTIL_FEE_PER_DAY, UTIL_FEE_PER_DAY);
    }
}
