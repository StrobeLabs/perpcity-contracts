// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { SafeCastLib } from "solady/src/utils/SafeCastLib.sol";

import { INT_Q96, Q192 } from "./Constants.sol";
import { SignedFixedPointMathLib } from "./SignedFixedPointMathLib.sol";
import { FundingState, Cumulatives } from "./Structs.sol";

/// @title PerpFundingLogic
/// @notice Accrues funding on raw perp balances and fractional maker inventory.
library PerpFundingLogic {
    using SafeCastLib for *;
    using SignedFixedPointMathLib for int256;

    /*//////////////////////////////////////////////////////////////////////////
                                   PRICE HELPERS
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Returns the quantized perp inventory per unit of liquidity at a price clamped to the range.
    function inventoryPerLiquidityX96(
        uint160 sqrtPrice,
        uint160 sqrtLower,
        uint160 sqrtUpper
    )
        internal
        pure
        returns (int256)
    {
        if (sqrtPrice >= sqrtUpper) return 0;
        return inverseSqrtPriceX96(sqrtPrice < sqrtLower ? sqrtLower : sqrtPrice) - inverseSqrtPriceX96(sqrtUpper);
    }

    /// @dev Returns the floored reciprocal square root price, scaled by 2^96.
    function inverseSqrtPriceX96(uint160 sqrtPriceX96) internal pure returns (int256) {
        return (Q192 / sqrtPriceX96).toInt256();
    }

    /*//////////////////////////////////////////////////////////////////////////
                                     INVENTORY
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Adds a raw perp-balance change to the aggregate funded base.
    function changeBase(FundingState storage state, int128 perpDelta) internal {
        state.baseX96 += int256(perpDelta) * INT_Q96;
    }

    /// @dev Settle the position first. Books V4's raw perp delta and quantized inventory separately; their rounding
    /// gap is socialized through funding correction.
    function changeLiquidity(
        FundingState storage state,
        uint160 sqrtPrice,
        uint160 sqrtLower,
        uint160 sqrtUpper,
        int128 liquidityDelta,
        int128 perpDelta
    )
        internal
    {
        changeBase(state, perpDelta);
        if (liquidityDelta == 0) return;
        state.inventoryX96 += int256(liquidityDelta) * inventoryPerLiquidityX96(sqrtPrice, sqrtLower, sqrtUpper);
        if (liquidityDelta > 0) state.makerLiquidity += int256(liquidityDelta).toUint256();
        else state.makerLiquidity -= (-int256(liquidityDelta)).toUint256();
    }

    /// @dev Exact change in the quantized inventory basis over a swap segment with constant liquidity.
    function inventoryChangeX96(
        uint160 sqrtBefore,
        uint160 sqrtAfter,
        uint128 liquidity
    )
        internal
        pure
        returns (int256)
    {
        return int256(uint256(liquidity)) * (inverseSqrtPriceX96(sqrtAfter) - inverseSqrtPriceX96(sqrtBefore));
    }

    /*//////////////////////////////////////////////////////////////////////////
                                      ACCRUAL
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Updates the supplied memory cumulatives using the quantized 2^192 / sqrtPrice inventory basis. Both
    /// correction divisions round toward positive assessments across all maker liquidity.
    function accrue(
        FundingState memory state,
        Cumulatives memory cumls,
        int256 fundingAccruedX96,
        uint160 sqrtPrice
    )
        internal
        pure
    {
        cumls.fundingX96 += fundingAccruedX96;
        // Retain the full product so per-tick integrals use exactly the same basis as aggregate inventory.
        cumls.fundingDivSqrtPX192 += fundingAccruedX96.sFullMulDiv(inverseSqrtPriceX96(sqrtPrice), 1, false);

        int256 exposureX96 = state.baseX96 + state.inventoryX96;
        if (state.makerLiquidity == 0) {
            // Capacity rules prohibit nonzero taker OI without makers, so no position holds perps.
            assert(exposureX96 == 0);
            return;
        }
        // exposureX96 * fundingX96 / Q192 is the unpaired assessment. Scale its opposite to Q128,
        // then divide by total liquidity. Both operations ceil for both signs, preventing a
        // receiver-favouring remainder without constraining aggregate liquidity to uint128.
        int256 totalCorrectionX128 = (-exposureX96).sFullMulDiv(fundingAccruedX96, 1 << 64, true);
        cumls.fundingCorrectionX128 += totalCorrectionX128.sFullMulDiv(1, state.makerLiquidity, true);
    }
}
