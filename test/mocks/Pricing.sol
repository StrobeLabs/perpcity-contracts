// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPricing} from "../../src/interfaces/modules/IPricing.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";

/// @title Pricing
/// @notice A basic implementation of a pricing module.
contract Pricing is IPricing {
    using FixedPointMathLib for *;

    /// @inheritdoc IPricing
    /// @dev Unused: this mock averages the amm price with the premium-adjusted index and applies no bound.
    uint256 public constant maxPremiumRatio = 0;

    /// @inheritdoc IPricing
    function fairPrice(uint256 ammPrice, uint256 index, uint256 emaAmmPrice, uint256 emaIndex)
        external
        pure
        returns (uint256)
    {
        uint256 adjustedIndex = index + emaAmmPrice;
        uint256 delta = adjustedIndex > emaIndex ? adjustedIndex - emaIndex : 0;
        return FixedPointMathLib.avg(ammPrice, delta);
    }
}
