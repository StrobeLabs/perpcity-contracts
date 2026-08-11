// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {BalanceDelta, toBalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Capacity} from "../../../src/libraries/Structs.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {LiquidityAmounts as LiqAmts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {Q96, Q96_RES, E6} from "../../../src/libraries/Constants.sol";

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
        return (equity <= 0 ? 0 : uint256(equity).fullMulDiv(E6, posVal)) >= refMr;
    }

    /// @dev Mirrors PerpLogic.calcCapacity (Mechanism D): capacity is the close-direction-executable perp within
    ///      the price-impact band. Long capacity is depth BELOW the price down to the band floor; short capacity is
    ///      depth ABOVE the price up to the band ceiling. Empty intersection is zero.
    function calcCapacity(
        uint160 sqrtAmmPrice,
        uint160 sqrtPriceLower,
        uint160 sqrtPriceUpper,
        uint128 liquidity,
        uint256 sqrtBandMin,
        uint256 sqrtBandMax
    ) external pure returns (Capacity memory cap) {
        uint256 longLo = uint256(sqrtPriceLower).max(sqrtBandMin);
        uint256 longHi = uint256(sqrtAmmPrice).min(sqrtPriceUpper);
        if (longLo < longHi) {
            cap.long = LiqAmts.getAmount0ForLiquidity(uint160(longLo), uint160(longHi), liquidity).toUint128();
        }

        uint256 shortLo = uint256(sqrtAmmPrice).max(sqrtPriceLower);
        uint256 shortHi = uint256(sqrtPriceUpper).min(sqrtBandMax);
        if (shortLo < shortHi) {
            cap.short = LiqAmts.getAmount0ForLiquidity(uint160(shortLo), uint160(shortHi), liquidity).toUint128();
        }
    }
}
