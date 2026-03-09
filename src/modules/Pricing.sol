// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPricing} from "../interfaces/modules/IPricing.sol";

/// @title Pricing
/// @notice A basic implementation of a pricing module
contract Pricing is IPricing {
    /// @inheritdoc IPricing
    function fairPrice(uint256 mark, uint256 index, uint256 emaMark, uint256 emaIndex) external view returns (uint256) {
        // TODO: return avg(mark, index + SHORT_EMA(mark - index))
        return mark;
    }
}