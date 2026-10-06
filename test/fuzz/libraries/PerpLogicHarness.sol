// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {BalanceDelta, toBalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Capacity} from "src/libraries/Structs.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {LiquidityAmounts as LiqAmts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {Q96, E6} from "src/libraries/Constants.sol";
import {PerpLogic} from "src/libraries/PerpLogic.sol";

contract PerpLogicHarness {
    using FixedPointMathLib for *;
    using SafeCastLib for uint256;

    function valPnlSimple(int128 amt0, int128 amt1, uint256 markP) external pure returns (uint256 posVal, int256 pnl) {
        BalanceDelta delta = toBalanceDelta(amt0, amt1);
        int256 perpVal = int256(amt0) * int256(markP) / int256(Q96);
        if (amt0 < 0) perpVal = -((-int256(amt0)) * int256(markP) / int256(Q96));
        posVal = uint256(perpVal < 0 ? -perpVal : perpVal);
        pnl = perpVal + delta.amount1();
    }

    function isHealthy(int256 equity, uint256 posVal, uint24 refMr) external pure returns (bool) {
        return (equity <= 0 ? 0 : uint256(equity).fullMulDiv(E6, posVal == 0 ? 1 : posVal)) >= refMr;
    }

    function calcCapacity(uint160 sqrtAmmPrice, uint160 sqrtPriceLower, uint160 sqrtPriceUpper, uint128 liquidity)
        external
        pure
        returns (Capacity memory cap)
    {
        if (liquidity == 0) return cap;
        if (sqrtAmmPrice <= sqrtPriceLower) {
            cap.long = LiqAmts.getAmount0ForLiquidity(sqrtPriceLower, sqrtPriceUpper, liquidity).toUint128();
        } else if (sqrtAmmPrice < sqrtPriceUpper) {
            cap.long = LiqAmts.getAmount0ForLiquidity(sqrtAmmPrice, sqrtPriceUpper, liquidity).toUint128();
            cap.short = LiqAmts.getAmount0ForLiquidity(sqrtPriceLower, sqrtAmmPrice, liquidity).toUint128();
        } else {
            cap.short = LiqAmts.getAmount0ForLiquidity(sqrtPriceLower, sqrtPriceUpper, liquidity).toUint128();
        }
    }

    function makerValPnl(
        int128 amt0,
        int128 amt1,
        uint160 sqrtAmmPrice,
        uint160 sqrtPriceLower,
        uint160 sqrtPriceUpper,
        uint128 liquidity,
        uint256 markPrice
    ) external pure returns (uint256 value, int256 pnl) {
        return PerpLogic.valPnl(
            toBalanceDelta(amt0, amt1), sqrtAmmPrice, sqrtPriceLower, sqrtPriceUpper, liquidity, markPrice
        );
    }

    function makerMarkLiqFeeBase(
        int128 amt0,
        int128 amt1,
        uint160 sqrtPriceLower,
        uint160 sqrtPriceUpper,
        uint128 liquidity,
        uint128 liquidityAmount,
        uint256 markPrice
    ) external pure returns (uint256) {
        return PerpLogic.makerMarkLiqFeeBase(
            toBalanceDelta(amt0, amt1), sqrtPriceLower, sqrtPriceUpper, liquidity, liquidityAmount, markPrice
        );
    }
}
