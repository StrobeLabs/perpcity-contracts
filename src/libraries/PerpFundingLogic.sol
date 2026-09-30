// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {INT_Q96, Q192} from "./Constants.sol";
import {FundingState, Position, Cumulatives} from "./Structs.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {SignedFixedPointMathLib} from "./SignedFixedPointMathLib.sol";

/// @dev Funding has its own fractional inventory ledger. Raw pool deltas continue to determine PnL and
/// execution. A single inverse-price basis makes inventory exactly additive across liquidity fragments.
/// The aggregate exposure discrepancy is reconciled across all maker liquidity on every accrual, with
/// rounding toward positive assessments. No position iteration or settlement-order-dependent pot is used.
library PerpFundingLogic {
    using SafeCastLib for *;
    using SignedFixedPointMathLib for int256;

    /*//////////////////////////////////////////////////////////////////////////
                                   PRICE HELPERS
    //////////////////////////////////////////////////////////////////////////*/

    function inventoryPerLiquidityX96(uint160 sqrtPrice, uint160 sqrtLower, uint160 sqrtUpper)
        internal
        pure
        returns (int256)
    {
        if (sqrtPrice >= sqrtUpper) return 0;
        return inverseSqrtPriceX96(sqrtPrice < sqrtLower ? sqrtLower : sqrtPrice) - inverseSqrtPriceX96(sqrtUpper);
    }

    function inverseSqrtPriceX96(uint160 sqrtPriceX96) internal pure returns (int256) {
        return (Q192 / sqrtPriceX96).toInt256();
    }

    /*//////////////////////////////////////////////////////////////////////////
                                     INVENTORY
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Adds an exact funded-base change to both the position and aggregate ledgers.
    function changeBase(FundingState storage state, Position memory pos, int256 baseDeltaX96) internal {
        pos.fundingBaseX96 += baseDeltaX96;
        state.baseX96 += baseDeltaX96;
    }

    /// @dev Folds V4's rounding gap into the funding base so `fundingBaseX96 == delta.amount0 × 2^96`.
    /// Call after this action's delta and liquidity base are both updated, and after funding for the elapsed
    /// interval has been settled on the pre-update base. The residue is pool dust; the funding correction
    /// socializes it across makers, so it pays and receives with the rest of the position.
    function rebaseToPerpBalance(FundingState storage state, Position memory pos) internal {
        int256 residueX96 = int256(pos.delta.amount0()) * INT_Q96 - pos.fundingBaseX96;
        if (residueX96 != 0) changeBase(state, pos, residueX96);
    }

    /// @dev Settle the old position before calling. Returns the funded-base change paired with the
    /// aggregate inventory change. Repeated liquidity changes therefore cannot generate funded exposure.
    function changeLiquidity(
        FundingState storage state,
        uint160 sqrtPrice,
        uint160 sqrtLower,
        uint160 sqrtUpper,
        int128 liquidityDelta
    ) internal returns (int256 baseDeltaX96) {
        if (liquidityDelta == 0) return 0;
        int256 inventoryDelta = int256(liquidityDelta) * inventoryPerLiquidityX96(sqrtPrice, sqrtLower, sqrtUpper);
        baseDeltaX96 = -inventoryDelta;
        state.baseX96 += baseDeltaX96;
        state.inventoryX96 += inventoryDelta;
        if (liquidityDelta > 0) state.makerLiquidity += int256(liquidityDelta).toUint256();
        else state.makerLiquidity -= (-int256(liquidityDelta)).toUint256();
    }

    /// @dev Removes a closing position's residual fractional base after its final funding settlement.
    function clearBase(FundingState storage state, int256 fundingBaseX96) internal {
        state.baseX96 -= fundingBaseX96;
    }

    /// @dev Exact change in the quantized inventory basis over a swap segment with constant liquidity.
    function inventoryChangeX96(uint160 sqrtBefore, uint160 sqrtAfter, uint128 liquidity)
        internal
        pure
        returns (int256)
    {
        return int256(uint256(liquidity)) * (inverseSqrtPriceX96(sqrtAfter) - inverseSqrtPriceX96(sqrtBefore));
    }

    /*//////////////////////////////////////////////////////////////////////////
                                      ACCRUAL
    //////////////////////////////////////////////////////////////////////////*/

    function accrue(FundingState memory state, Cumulatives memory cumls, int256 fundingAccruedX96, uint160 sqrtPrice)
        internal
        pure
    {
        cumls.fundingX96 += fundingAccruedX96;
        // Retain the full product so per-tick integrals use exactly the same basis as aggregate inventory.
        cumls.fundingDivSqrtPX192 += fundingAccruedX96.sFullMulDiv(inverseSqrtPriceX96(sqrtPrice), 1, false);

        int256 exposureX96 = state.baseX96 + state.inventoryX96;
        if (state.makerLiquidity == 0) {
            // Capacity rules prohibit nonzero taker OI without makers; the final close clears the ledger.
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
