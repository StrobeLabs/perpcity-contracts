// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {BalanceDelta, toBalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Capacity} from "../../../src/libraries/SharedStructs.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {LiquidityAmounts as LiqAmts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {Q96, Q96_RES, E6} from "../../../src/libraries/Constants.sol";
import {PositionValueTooLow} from "../../../src/libraries/Errors.sol";

contract PerpLogicHarness {
    using FixedPointMathLib for *;

    function valPnlSimple(int128 amt0, int128 amt1, uint256 markP) external pure returns (uint256 posVal, int256 pnl) {
        BalanceDelta delta = toBalanceDelta(amt0, amt1);
        int256 perpVal = int256(amt0) * int256(markP) / int256(Q96);
        if (amt0 < 0) perpVal = -((-int256(amt0)) * int256(markP) / int256(Q96));
        posVal = uint256(perpVal < 0 ? -perpVal : perpVal);
        pnl = perpVal + delta.amount1();
    }

    function isHealthy(int256 equity, uint256 posVal, uint24 refMr) external pure returns (bool) {
        if (posVal == 0) revert PositionValueTooLow();
        uint256 marginRatio = equity <= 0 ? 0 : uint256(equity).fullMulDiv(E6, posVal);
        return marginRatio >= refMr;
    }

    function calcCapacity(uint160 sqrtAmmPrice, uint160 sqrtPriceLower, uint160 sqrtPriceUpper, uint128 liquidity)
        external
        pure
        returns (Capacity memory cap)
    {
        if (liquidity == 0) return cap;
        if (sqrtAmmPrice <= sqrtPriceLower) {
            cap.long = uint128(LiqAmts.getAmount0ForLiquidity(sqrtPriceLower, sqrtPriceUpper, liquidity));
        } else if (sqrtAmmPrice < sqrtPriceUpper) {
            cap.long = uint128(LiqAmts.getAmount0ForLiquidity(sqrtAmmPrice, sqrtPriceUpper, liquidity));
            cap.short = uint128(LiqAmts.getAmount0ForLiquidity(sqrtPriceLower, sqrtAmmPrice, liquidity));
        } else {
            cap.short = uint128(LiqAmts.getAmount0ForLiquidity(sqrtPriceLower, sqrtPriceUpper, liquidity));
        }
    }
}
