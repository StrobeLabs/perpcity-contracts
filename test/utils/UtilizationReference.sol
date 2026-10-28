// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { Maker, UtilizationBand } from "src/libraries/Structs.sol";

library UtilizationReference {
    using FixedPointMathLib for uint256;

    function capacityX64(
        Maker memory maker,
        uint160 price,
        UtilizationBand memory band
    )
        internal
        pure
        returns (uint256 longX64, uint256 shortX64)
    {
        if (band.lower >= band.upper || price < band.lower || price > band.upper) return (0, 0);
        uint256 lower = uint256(TickMath.getSqrtPriceAtTick(maker.tickLower)).max(band.lower);
        uint256 upper = uint256(TickMath.getSqrtPriceAtTick(maker.tickUpper)).min(band.upper);
        if (lower >= upper) return (0, 0);
        if (lower < price) longX64 = amount0X64(lower, upper.min(price), maker.liquidity);
        if (upper > price) shortX64 = amount0X64(lower.max(price), upper, maker.liquidity);
    }

    function amount0X64(uint256 lower, uint256 upper, uint128 liquidity) internal pure returns (uint256) {
        return (uint256(liquidity) << 96).fullMulDiv(upper - lower, upper).fullMulDiv(1 << 64, lower);
    }
}
