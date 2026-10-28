// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { IPriceImpact } from "src/interfaces/modules/IPriceImpact.sol";
import { Q96 } from "src/libraries/Constants.sol";

contract WidePriceImpact is IPriceImpact {
    function sqrtPriceBounds(
        uint256,
        uint256,
        uint256,
        uint256,
        uint256
    )
        external
        pure
        returns (uint256 sqrtMin, uint256 sqrtMax)
    {
        return (0, type(uint160).max);
    }
}

/// @dev Price-impact band of +/-1% around the AMM price.
contract NarrowPriceImpact is IPriceImpact {
    using FixedPointMathLib for *;

    uint256 internal constant MIN_FACTOR = 0.99e18;
    uint256 internal constant MAX_FACTOR = 1.01e18;

    function sqrtPriceBounds(
        uint256 ammPrice,
        uint256,
        uint256,
        uint256,
        uint256
    )
        external
        pure
        returns (uint256 sqrtMin, uint256 sqrtMax)
    {
        sqrtMin = ammPrice.mulWad(MIN_FACTOR).mulSqrt(Q96);
        sqrtMax = ammPrice.mulWad(MAX_FACTOR).mulSqrt(Q96);
    }
}

/// @dev A price-impact band the test sets directly, open until set.
contract SettableBand is IPriceImpact {
    uint256 internal sqrtMin;
    uint256 internal sqrtMax = type(uint160).max;

    function setBand(uint256 sqrtMin_, uint256 sqrtMax_) external {
        (sqrtMin, sqrtMax) = (sqrtMin_, sqrtMax_);
    }

    function sqrtPriceBounds(uint256, uint256, uint256, uint256, uint256) external view returns (uint256, uint256) {
        return (sqrtMin, sqrtMax);
    }
}
