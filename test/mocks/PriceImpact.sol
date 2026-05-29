// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPriceImpact} from "../../src/interfaces/modules/IPriceImpact.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {Q96} from "../../src/libraries/Constants.sol";

/// @title PriceImpact
/// @notice A basic implementation of a price impact module.
contract PriceImpact is IPriceImpact {
    using FixedPointMathLib for *;

    uint256 public constant MAX_DEVIATION = 0.1e18; // 10% deviation from EMA
    uint256 public constant MIN_FACTOR = 0.9e18; // 90% of EMA
    uint256 public constant MAX_FACTOR = 1.1e18; // 110% of EMA

    function sqrtPriceBounds(uint256, uint256, uint256 emaAmmPrice, uint256)
        external
        pure
        returns (uint256 sqrtMin, uint256 sqrtMax)
    {
        sqrtMin = emaAmmPrice.mulWad(MIN_FACTOR).mulSqrt(Q96);
        sqrtMax = emaAmmPrice.mulWad(MAX_FACTOR).mulSqrt(Q96);
    }
}
