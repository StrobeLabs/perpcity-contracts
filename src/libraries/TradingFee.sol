// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.26;

import {IPerpManager} from "../interfaces/IPerpManager.sol";
import {FixedPoint96} from "./FixedPoint96.sol";
import {MoreSignedMath} from "./MoreSignedMath.sol";
import {PerpLogic} from "./PerpLogic.sol";
import {UniswapV4Utility} from "./UniswapV4Utility.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";

// a library with a function to calculate a dynamic fee based on liquidity and volatility
// as liquidity grows, the fee decays from startFee, approaching targetFee asymptotically
// at any point, high volatility will increase the fee, up to maxFeeMultiplier * baseFee
library TradingFee {
    using StateLibrary for IPoolManager;
    using FixedPointMathLib for *;
    using SafeCastLib for *;
    using UniswapV4Utility for IPoolManager;
    using PerpLogic for *;
    using MoreSignedMath for int256;

    struct Config {
        uint128 baseFeeX96; // current percent fee if volatility is zero (e.g. 0.05 = 5%)
        uint128 startFeeX96; // percent fee when liquidity is zero and volatility is zero (e.g. 0.05 = 5%)
        uint128 targetFeeX96; // percent fee the curve approaches as liquidity is added and volatility is zero
        uint128 decay; // constant controlling how quickly the fee decays from startFee to targetFee as liquidity increases; higher values mean slower decay
        uint128 volatilityScalerX96; // constant scaling how much volatility affects the fee (e.g. 0 means no impact, 0.05 means higher impact)
        uint128 maxFeeMultiplierX96; // constant controlling the maximum percent fee when volatility is very high (e.g. 1.5 means 150% of baseFee)
    }

    // updates the portion of the overall fee function that is based on liquidity (baseFeeX96)
    function updateBaseFeeX96(IPerpManager.Perp storage perp, IPerpManager.ExternalContracts storage c) internal {
        Config storage config = perp.tradingFeeConfig;

        console2.log("config.baseFeeX96: ", config.baseFeeX96);
        console2.log("config.startFeeX96: ", config.startFeeX96);
        console2.log("config.targetFeeX96: ", config.targetFeeX96);
        console2.log("config.decay: ", config.decay);
        console2.log("config.volatilityScalerX96: ", config.volatilityScalerX96);
        console2.log("config.maxFeeMultiplierX96: ", config.maxFeeMultiplierX96);

        // calculate the weighted liquidity through dividing by the decay constant
        uint128 liquidity = c.poolManager.getLiquidity(perp.key.toId());
        console2.log("liquidity: ", liquidity);
        uint256 weightedLiqX96 = liquidity.mulDiv(FixedPoint96.UINT_Q96, config.decay);
        console2.log("weightedLiqX96: ", weightedLiqX96);

        // baseFee = targetFee + (startFee - targetFee) / (weightedLiq + 1)
        int256 targetFeeX96 = config.targetFeeX96.toInt256();
        config.baseFeeX96 = (
            targetFeeX96
                + (config.startFeeX96.toInt256() - targetFeeX96).mulDivSigned(
                    FixedPoint96.INT_Q96, weightedLiqX96 + FixedPoint96.UINT_Q96
                )
        ).toUint256().toUint128();
    }

    // uses the current baseFee to calculate the current tradingFee based on volatility's impact
    function calculateTradingFeeX96(
        IPerpManager.Perp storage perp,
        IPerpManager.ExternalContracts storage c
    )
        internal
        view
        returns (uint128)
    {
        Config memory config = perp.tradingFeeConfig;

        (uint256 sqrtPriceX96, int24 currentTick) = c.poolManager.getSqrtPriceX96AndTick(perp.key.toId());

        // get mark and markTwap, used to calculate volatility
        uint256 markX96 = sqrtPriceX96.toPriceX96();
        uint256 markTwapX96 = perp.getTWAP(perp.twapWindow, currentTick);

        // sqrtVolatility = |(mark / markTwap) - 1|
        uint256 sqrtVolatilityX96 =
            (int256(markX96.mulDiv(FixedPoint96.UINT_Q96, markTwapX96)) - FixedPoint96.INT_Q96).abs();
        // volatility = sqrtVolatility ^ 2
        uint256 volatilityX96 = sqrtVolatilityX96.mulDiv(sqrtVolatilityX96, FixedPoint96.UINT_Q96);
        // volatilityFee = volatilityScaler * volatility
        // this is just the portion of the fee that is based on volatility; it is not the entire fee
        uint256 volatilityFeeX96 = config.volatilityScalerX96.mulDiv(volatilityX96, FixedPoint96.UINT_Q96);

        // maxFee = maxFeeMultiplier * baseFee
        uint256 maxFeeX96 = config.maxFeeMultiplierX96.mulDiv(config.baseFeeX96, FixedPoint96.UINT_Q96);

        // tradingFee = min(baseFee + volatilityFee, maxFee)
        return FixedPointMathLib.min(config.baseFeeX96 + volatilityFeeX96, maxFeeX96).toUint128();
    }
}
