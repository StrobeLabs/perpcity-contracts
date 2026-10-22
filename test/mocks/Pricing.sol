// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {FixedPointMathLib} from "solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "solady/src/utils/SafeCastLib.sol";
import {IPricing} from "src/interfaces/modules/IPricing.sol";

/// @dev Marks at the average of the AMM price and the index.
contract SpotIndexPricing is IPricing {
    function fairPrice(uint256 ammPrice, uint256 index, uint256, uint256) external pure returns (uint256) {
        return FixedPointMathLib.avg(ammPrice, index);
    }
}

/// @dev Marks at the AMM price.
contract AmmPricing is IPricing {
    function fairPrice(uint256 ammPrice, uint256, uint256, uint256) external pure returns (uint256) {
        return ammPrice;
    }
}
