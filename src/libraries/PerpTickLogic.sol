// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerp} from "../interfaces/IPerp.sol";
import {E6, POOL_MANAGER, Q128, TICK_SPACING} from "./Constants.sol";
import {Errors} from "./Errors.sol";
import {BitmapCache, FeeQuote, PerpStorage, Snapshot, SwapFeeTotals, TickInfo} from "./Structs.sol";
import {PerpFundingLogic} from "./PerpFundingLogic.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {BitMath} from "@uniswap/v4-core/src/libraries/BitMath.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {TickBitmap} from "@uniswap/v4-core/src/libraries/TickBitmap.sol";
import {LiquidityMath} from "@uniswap/v4-core/src/libraries/LiquidityMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";

library PerpTickLogic {
    using FixedPointMathLib for *;

    /*//////////////////////////////////////////////////////////////////////////
                                 LIQUIDITY AMOUNTS
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Token0 capacity at X64 precision; shifting by 64 gives V4's floored whole-atom amount.
    function getAmount0X64(uint160 lower, uint160 upper, uint128 liquidity) internal pure returns (uint256) {
        uint256 numerator = (uint256(liquidity) << 96).fullMulDiv(upper - lower, upper);
        return numerator.fullMulDiv(1 << 64, lower);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                   TICK CROSSING
    //////////////////////////////////////////////////////////////////////////*/

    function crossTicksAndAccrueSwapFees(
        PerpStorage storage s,
        PoolId poolId,
        Snapshot memory snap,
        int24 endingTick,
        uint160 endingSqrtPrice,
        bool zeroForOne,
        uint128 liquidity
    ) external returns (SwapFeeTotals memory feeTotals) {
        // Search inclusively from the pre-swap tick in both directions. A zero-for-one swap can cross
        // `snap.tick` itself when it is an initialized boundary the price descends through; starting at
        // `snap.tick - 1` skipped it and left that tick's funding/LP outside-growth stale. The lte search
        // returns `snap.tick` only when it is initialized, and the gt search (one-for-zero) still excludes
        // it, so this is a no-op for one-for-zero.
        int24 tick = snap.tick;
        uint160 sqrtPrice = snap.sqrtAmmPrice;
        FeeQuote memory quote;
        quote.protocolFee = s.protocolFee;
        // A swap that finishes in the tick it started in cannot have crossed an initialized tick.
        // The bitmap read exists only to find those ticks, so settle the one segment directly.
        if (tick == endingTick) {
            if (sqrtPrice != endingSqrtPrice && liquidity != 0) {
                s.fundingState
                .inventoryX96 += PerpFundingLogic.inventoryChangeX96(sqrtPrice, endingSqrtPrice, liquidity);
            }
            _accrueSwapSegmentFees(s, snap, sqrtPrice, endingSqrtPrice, liquidity, quote, feeTotals);
            return feeTotals;
        }

        bool isInitialized;
        BitmapCache memory bitmap;

        while (true) {
            (int24 nextTick, bool nextInitialized) = nextInitializedTickWithinOneWord(poolId, tick, zeroForOne, bitmap);
            // Cross initialized ticks in (endingTick, snap.tick] for zero-for-one and (snap.tick, endingTick]
            // for one-for-zero: include the upper boundary, exclude the lower. Zero-for-one therefore stops
            // at (not past) endingTick, mirroring V4's post-swap tick and avoiding an over-cross.
            if (zeroForOne ? nextTick <= endingTick : nextTick > endingTick) {
                s.fundingState
                .inventoryX96 += PerpFundingLogic.inventoryChangeX96(sqrtPrice, endingSqrtPrice, liquidity);
                _accrueSwapSegmentFees(s, snap, sqrtPrice, endingSqrtPrice, liquidity, quote, feeTotals);
                break;
            }

            uint160 nextSqrtPrice = TickMath.getSqrtPriceAtTick(nextTick);
            s.fundingState.inventoryX96 += PerpFundingLogic.inventoryChangeX96(sqrtPrice, nextSqrtPrice, liquidity);
            _accrueSwapSegmentFees(s, snap, sqrtPrice, nextSqrtPrice, liquidity, quote, feeTotals);

            isInitialized = nextInitialized;
            tick = nextTick;
            if (isInitialized) {
                TickInfo storage tickInfo = s.ticks[tick];
                tickInfo.cumlFundingOppX96 = s.cumls.fundingX96 - tickInfo.cumlFundingOppX96;
                tickInfo.cumlFundingDivSqrtPOppX192 = s.cumls.fundingDivSqrtPX192 - tickInfo.cumlFundingDivSqrtPOppX192;
                // LP fee growth wraps by design, as in Uniswap; only deltas are meaningful.
                unchecked {
                    tickInfo.lpFeeGrowthOutsideX128 = s.cumls.lpFeeGrowthGlobalX128 - tickInfo.lpFeeGrowthOutsideX128;
                }

                (, int128 liquidityNet) = StateLibrary.getTickLiquidity(POOL_MANAGER, poolId, tick);
                if (zeroForOne) liquidityNet = -liquidityNet;
                liquidity = LiquidityMath.addDelta(liquidity, liquidityNet);
            }

            sqrtPrice = nextSqrtPrice;
            if (zeroForOne) tick--;
        }

        if (snap.tick != endingTick) emit IPerp.TicksCrossed(snap.tick, endingTick, zeroForOne);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                    TICK BITMAP
    //////////////////////////////////////////////////////////////////////////*/

    function nextInitializedTickWithinOneWord(PoolId poolId, int24 tick, bool lte)
        internal
        view
        returns (int24 next, bool initialized)
    {
        BitmapCache memory bitmap;
        return nextInitializedTickWithinOneWord(poolId, tick, lte, bitmap);
    }

    function nextInitializedTickWithinOneWord(PoolId poolId, int24 tick, bool lte, BitmapCache memory bitmap)
        internal
        view
        returns (int24 next, bool initialized)
    {
        // Like V4's bitmap search, the arithmetic is bounded by the pool tick domain. With
        // spacing 30, a word-edge result is at most 7,680 ticks away and still fits in int24.
        unchecked {
            int24 compressed = TickBitmap.compress(tick, TICK_SPACING);

            if (lte) {
                (int16 wordPos, uint8 bitPos) = TickBitmap.position(compressed);
                uint256 mask = type(uint256).max >> (uint256(type(uint8).max) - bitPos);
                uint256 masked = _bitmapWord(poolId, wordPos, bitmap) & mask;

                initialized = masked != 0;
                next = initialized
                    ? (compressed - int24(uint24(bitPos - BitMath.mostSignificantBit(masked)))) * TICK_SPACING
                    : (compressed - int24(uint24(bitPos))) * TICK_SPACING;
            } else {
                (int16 wordPos, uint8 bitPos) = TickBitmap.position(++compressed);
                uint256 mask = ~((uint256(1) << bitPos) - 1);
                uint256 masked = _bitmapWord(poolId, wordPos, bitmap) & mask;

                initialized = masked != 0;
                next = initialized
                    ? (compressed + int24(uint24(BitMath.leastSignificantBit(masked) - bitPos))) * TICK_SPACING
                    : (compressed + int24(uint24(type(uint8).max - bitPos))) * TICK_SPACING;
            }
        }
    }

    /// @dev Stops once a buy can fill `remaining`; otherwise finds the in-band book's top (`sqrtPrice` if none).
    function topOfBook(
        PoolId poolId,
        int24 tick,
        uint160 sqrtPrice,
        uint128 liquidity,
        uint160 sqrtCap,
        uint256 remaining
    ) internal view returns (uint160 top) {
        top = sqrtPrice;
        while (true) {
            (int24 nextTick, bool initialized) = nextInitializedTickWithinOneWord(poolId, tick, false);
            uint160 nextSqrtPrice = TickMath.getSqrtPriceAtTick(nextTick);
            if (liquidity != 0) {
                uint160 end = uint160(uint256(nextSqrtPrice).min(sqrtCap));
                // Match V4's floored output per segment, including uninitialized bitmap-word boundaries.
                uint256 available = SqrtPriceMath.getAmount0Delta(sqrtPrice, end, liquidity, false);
                if (available >= remaining) return end;
                remaining -= available;
            }
            if (nextSqrtPrice >= sqrtCap) return liquidity == 0 ? top : sqrtCap;
            if (initialized) {
                (, int128 liquidityNet) = StateLibrary.getTickLiquidity(POOL_MANAGER, poolId, nextTick);
                liquidity = LiquidityMath.addDelta(liquidity, liquidityNet);
                if (liquidity == 0) top = nextSqrtPrice;
            }
            tick = nextTick;
            sqrtPrice = nextSqrtPrice;
        }
    }

    /*//////////////////////////////////////////////////////////////////////////
                                      PRIVATE
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Quotes against the liquidity that filled this segment. V4 rounds each step's token1 up for a buy's
    /// input and down for a sell's output, so the segment volumes sum to the pool's |amount1|. LP fees round up
    /// per segment for attribution; creator and insurance numerators are rounded once after the full replay.
    function _accrueSwapSegmentFees(
        PerpStorage storage s,
        Snapshot memory snap,
        uint160 sqrtPriceA,
        uint160 sqrtPriceB,
        uint128 liquidity,
        FeeQuote memory quote,
        SwapFeeTotals memory feeTotals
    ) private {
        if (sqrtPriceA == sqrtPriceB || liquidity == 0) return;

        // The module interface requires a stable quote for fixed liquidity and the frozen pre-swap prices.
        if (quote.liquidity != liquidity) {
            (quote.creatorFee, quote.insuranceFee, quote.lpFee) = s.modules.fees.fees(liquidity, snap.spots, snap.emas);
            _validateSwapFeeRates(quote.protocolFee, quote.creatorFee, quote.insuranceFee, quote.lpFee);
            quote.liquidity = liquidity;
        }

        bool roundUp = sqrtPriceB > sqrtPriceA;
        uint256 volume = SqrtPriceMath.getAmount1Delta(sqrtPriceA, sqrtPriceB, liquidity, roundUp);
        feeTotals.creatorFeeNumerator += volume * quote.creatorFee;
        feeTotals.insuranceFeeNumerator += volume * quote.insuranceFee;
        uint256 lpFeeAmt = volume.fullMulDivUp(quote.lpFee, E6);
        feeTotals.lpFeeAmt += lpFeeAmt;
        // LP fee growth wraps by design, as in Uniswap; only deltas are meaningful.
        unchecked {
            if (lpFeeAmt != 0) s.cumls.lpFeeGrowthGlobalX128 += lpFeeAmt.fullMulDiv(Q128, liquidity);
        }
    }

    function _bitmapWord(PoolId poolId, int16 wordPos, BitmapCache memory bitmap) private view returns (uint256) {
        // Offset the unsigned word position so zero always denotes an empty cache, including for word zero.
        uint256 key = uint256(uint16(wordPos)) + 1;
        if (bitmap.key != key) {
            bitmap.key = key;
            bitmap.word = StateLibrary.getTickBitmap(POOL_MANAGER, poolId, wordPos);
        }
        return bitmap.word;
    }

    function _validateSwapFeeRates(uint256 protocolFee, uint24 creatorFee, uint24 insuranceFee, uint24 lpFee)
        private
        pure
    {
        uint256 moduleFee = uint256(creatorFee) + insuranceFee + lpFee;
        require(moduleFee <= E6 && protocolFee <= E6 - moduleFee, Errors.AggregateSwapFeesTooHigh());
    }
}
