// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPricing} from "../interfaces/modules/IPricing.sol";

/// @title Pricing
/// @notice Pricing module that averages the premium-adjusted index with the current amm price:
///         fairPrice = (index + emaAmmPrice - emaIndex + ammPrice) / 2.
/// @dev The premium-adjusted index carries the amm-vs-index EMA spread (emaAmmPrice - emaIndex) onto the
///      current index, and the result is averaged with the live amm price. Bounding how far the mark can
///      drift from the index is the price impact module's responsibility, so this module applies no
///      deviation clamp of its own.
contract Pricing is IPricing {
    /// @inheritdoc IPricing
    /// @dev The signed EMA premium (emaAmmPrice - emaIndex) is applied to the full numerator before the
    ///      nonzero floor, so a negative premium is subtracted from (index + ammPrice) rather than flooring
    ///      an intermediate term. The result is floored at 1 because the mark price must be nonzero and a
    ///      reverting pricing module would freeze every market action.
    function fairPrice(uint256 ammPrice, uint256 index, uint256 emaAmmPrice, uint256 emaIndex)
        external
        pure
        override
        returns (uint256)
    {
        // fair = (index + emaAmmPrice - emaIndex + ammPrice) / 2
        uint256 gross = index + emaAmmPrice + ammPrice;
        uint256 fair = gross > emaIndex ? (gross - emaIndex) / 2 : 0;

        // the mark price must be a valid nonzero price
        return fair == 0 ? 1 : fair;
    }
}
