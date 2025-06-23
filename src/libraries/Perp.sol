// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.26;

import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { FullMath } from "@uniswap/v4-core/src/libraries/FullMath.sol";
import { FixedPoint96 } from "./FixedPoint96.sol";
import { LiquidityAmounts } from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import { Positions } from "./Positions.sol";
import { Tick } from "./Tick.sol";
import { MoreSignedMath } from "./MoreSignedMath.sol";
import { SafeCast } from "@uniswap/v4-core/src/libraries/SafeCast.sol";
import { IBeacon } from "../interfaces/IBeacon.sol";

library Perp {
    using SafeCast for uint256;
    using SafeCast for int256;

    struct Info {
        PoolKey poolKey;
        address beacon;
        uint24 tradingFee;
        MarginBounds marginBounds;
        LeverageBounds leverageBounds;
        uint128 liquidationFeeX96;
        uint128 liquidationFeeSplitX96;
        int128 premiumPerSecondX96;
        int128 twPremiumX96;
        int128 twPremiumDivBySqrtMarkX96;
        int128 lastGrowthUpdate;
        int128 fundingInterval;
        uint128 nextTakerPosId;
        mapping(uint256 => Positions.TakerInfo) takerPositions;
        mapping(uint256 => Positions.MakerInfo) makerPositions;
        mapping(int24 => Tick.GrowthInfo) tickGrowthInfo;
    }

    struct MarginBounds {
        uint128 minOpeningMargin;
        uint128 maxOpeningMargin;
    }

    struct LeverageBounds {
        uint128 minOpeningLeverageX96;
        uint128 maxOpeningLeverageX96;
        uint256 liquidationLeverageX96;
    }

    error OpeningMarginOutOfBounds(uint128 margin, uint128 minMargin, uint128 maxMargin);
    error OpeningLeverageOutOfBounds(uint256 leverageX96, uint128 minLeverageX96, uint128 maxLeverageX96);

    function validateOpeningMargin(MarginBounds memory self, uint128 margin) internal pure {
        if (margin < self.minOpeningMargin || margin > self.maxOpeningMargin) {
            revert OpeningMarginOutOfBounds(margin, self.minOpeningMargin, self.maxOpeningMargin);
        }
    }

    function validateOpeningLeverage(LeverageBounds memory self, uint256 leverageX96) internal pure {
        if (leverageX96 < self.minOpeningLeverageX96 || leverageX96 > self.maxOpeningLeverageX96) {
            revert OpeningLeverageOutOfBounds(leverageX96, self.minOpeningLeverageX96, self.maxOpeningLeverageX96);
        }
    }

    function isPositionLiquidatable(
        LeverageBounds memory self,
        uint256 notional,
        uint256 effectiveMargin,
        uint256 liquidationFee
    )
        internal
        pure
        returns (bool)
    {
        return FullMath.mulDiv(notional, FixedPoint96.UINT_Q96, (effectiveMargin - liquidationFee))
            <= self.liquidationLeverageX96;
    }

    function calculateMakerNotional(
        uint160 sqrtPriceX96,
        uint160 sqrtPriceLowerX96,
        uint160 sqrtPriceUpperX96,
        uint128 liquidity
    )
        internal
        pure
        returns (uint256 notional)
    {
        // Convert liquidity to token amounts at current price
        (uint256 currency0Amount, uint256 currency1Amount) =
            LiquidityAmounts.getAmountsForLiquidity(sqrtPriceX96, sqrtPriceLowerX96, sqrtPriceUpperX96, liquidity);

        // Convert currency0Amount (perp contracts) to their value in currency1 (USD)
        uint256 currency0Notional =
            FullMath.mulDiv(currency0Amount, sqrtPriceX96ToPriceX96(sqrtPriceX96), FixedPoint96.UINT_Q96);

        // currency1Amount is already in USD, so its notional value is its amount
        notional = currency0Notional + currency1Amount;
    }

    function sqrtPriceX96ToPriceX96(uint256 sqrtPriceX96) internal pure returns (uint256) {
        return FullMath.mulDiv(sqrtPriceX96, sqrtPriceX96, FixedPoint96.UINT_Q96);
    }

    function updateGrowthVariables(Info storage self, uint160 sqrtPriceX96) internal {
        int128 timeSinceLastUpdate = block.timestamp.toInt128() - self.lastGrowthUpdate;

        self.twPremiumX96 += self.premiumPerSecondX96 * timeSinceLastUpdate;

        self.twPremiumDivBySqrtMarkX96 += MoreSignedMath.mulDiv(
            self.premiumPerSecondX96, int256(timeSinceLastUpdate) * FixedPoint96.INT_Q96, sqrtPriceX96
        ).toInt128();

        self.lastGrowthUpdate = block.timestamp.toInt128();
    }

    function updatePremiumPerSecond(Info storage self, uint160 sqrtPriceX96) internal {
        uint256 markPriceX96 = sqrtPriceX96ToPriceX96(sqrtPriceX96);

        (uint256 indexPriceX96,) = IBeacon(self.beacon).getData();

        self.premiumPerSecondX96 = ((int256(markPriceX96) - int256(indexPriceX96)) / self.fundingInterval).toInt128();
    }
}
