// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {LiquidityMath} from "@uniswap/v4-core/src/libraries/LiquidityMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {FixedPointMathLib} from "solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "solady/src/utils/SafeCastLib.sol";

import {IPerp} from "../interfaces/IPerp.sol";
import {MAX_SQRT_PRICE_X96, MIN_SQRT_PRICE_X96, POOL_MANAGER, Q128, Q96} from "./Constants.sol";
import {PerpAmmLogic} from "./PerpAmmLogic.sol";
import {
    BitmapCache,
    Capacity,
    Cumulatives,
    Cursor,
    Maker,
    PerpStorage,
    PricePair,
    Segment,
    Step,
    Taker,
    UtilizationBand
} from "./Structs.sol";

/// @title PerpUtilizationLogic
/// @notice Allocates utilization fees to strict-band closing liquidity and the reserve.
library PerpUtilizationLogic {
    using FixedPointMathLib for uint256;
    using SafeCastLib for uint256;

    /*//////////////////////////////////////////////////////////////////////////
                                    BAND REFRESH
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Caches the strict band and current closing capacity for the next fee period.
    /// @dev When the pool has not changed and the strict band is unchanged, the cached capacity is already the
    /// value a fresh walk would store.
    ///
    /// @param s The market storage to update.
    /// @param poolId The market's Uniswap V4 pool ID.
    /// @param mark The mark price, scaled by 2^96.
    /// @param spots The AMM spot price and index, scaled by 2^96.
    /// @param emas The AMM-price and index EMAs, scaled by 2^96.
    /// @param poolMutated Whether pool price or liquidity changed since capacity was cached.
    function refresh(
        PerpStorage storage s,
        PoolId poolId,
        uint256 mark,
        PricePair memory spots,
        PricePair memory emas,
        bool poolMutated
    ) external {
        (uint256 lower, uint256 upper) = s.modules.priceImpact
            .sqrtPriceBounds(spots.ammPrice, spots.index, emas.ammPrice, emas.index, mark);
        lower = lower.max(MIN_SQRT_PRICE_X96).min(MAX_SQRT_PRICE_X96);
        upper = upper.max(MIN_SQRT_PRICE_X96).min(MAX_SQRT_PRICE_X96);
        // Clamped into [MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96] above, so the narrowing casts are lossless.
        UtilizationBand memory band = UtilizationBand({lower: uint128(lower), upper: uint128(upper)});
        if (!poolMutated) {
            UtilizationBand memory cached = s.utilizationBand;
            if (band.lower == cached.lower && band.upper == cached.upper) {
                emit IPerp.CapacityUpdated(s.cap);
                return;
            }
        }
        s.utilizationBand = band;
        (uint160 price, int24 tick,,) = StateLibrary.getSlot0(POOL_MANAGER, poolId);
        Capacity memory cap;
        if (_inside(price, band)) {
            uint128 liquidity = StateLibrary.getLiquidity(POOL_MANAGER, poolId);
            BitmapCache memory bitmap;
            cap.long =
                (_capacity(poolId, uint160(lower), true, Cursor(price, tick, liquidity), bitmap) >> 64).toUint128();
            cap.short =
                (_capacity(poolId, uint160(upper), false, Cursor(price, tick, liquidity), bitmap) >> 64).toUint128();
        }
        s.cap = cap;
        emit IPerp.CapacityUpdated(cap);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                   FEE ALLOCATION
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Allocates the elapsed period's maker rewards without changing pool or funding state.
    /// @param s The market storage to update.
    /// @param poolId The market's Uniswap V4 pool ID.
    /// @param longFeeX96 The elapsed long-side fee per perp atom, scaled by 2^96.
    /// @param shortFeeX96 The elapsed short-side fee per perp atom, scaled by 2^96.
    function accrue(PerpStorage storage s, PoolId poolId, uint256 longFeeX96, uint256 shortFeeX96) external {
        (uint256 longReward, uint256 longReserveX96) = split(longFeeX96, s.oi.long, s.cap.long);
        (uint256 shortReward, uint256 shortReserveX96) = split(shortFeeX96, s.oi.short, s.cap.short);
        if (longReward != 0) _distribute(s, poolId, s.utilizationBand.lower, true, longReward);
        if (shortReward != 0) _distribute(s, poolId, s.utilizationBand.upper, false, shortReward);
        if (longFeeX96 != 0 || shortFeeX96 != 0) {
            emit IPerp.UtilizationAccrued(
                s.oi.long,
                s.oi.short,
                s.cap.long,
                s.cap.short,
                longReward,
                shortReward,
                longReserveX96.fullMulDiv(s.oi.long, Q96),
                shortReserveX96.fullMulDiv(s.oi.short, Q96)
            );
        }
    }

    /// @notice Returns pending utilization fee growth inside a maker's range.
    /// @param s The market storage to read.
    /// @param poolId The market's Uniswap V4 pool ID.
    /// @param maker The maker range and settlement checkpoints.
    /// @param longFeeX96 The elapsed long-side fee per perp atom, scaled by 2^96.
    /// @param shortFeeX96 The elapsed short-side fee per perp atom, scaled by 2^96.
    /// @return growth The additional fee growth inside the maker range, scaled by 2^128.
    function previewGrowth(
        PerpStorage storage s,
        PoolId poolId,
        Maker memory maker,
        uint256 longFeeX96,
        uint256 shortFeeX96
    ) external view returns (uint256 growth) {
        (uint256 longReward,) = split(longFeeX96, s.oi.long, s.cap.long);
        (uint256 shortReward,) = split(shortFeeX96, s.oi.short, s.cap.short);
        uint160 lower = TickMath.getSqrtPriceAtTick(maker.tickLower);
        uint160 upper = TickMath.getSqrtPriceAtTick(maker.tickUpper);
        // LP fee growth wraps by design, as in Uniswap; only deltas are meaningful.
        unchecked {
            growth = _preview(poolId, s.utilizationBand.lower, true, longReward, lower, upper)
                + _preview(poolId, s.utilizationBand.upper, false, shortReward, lower, upper);
        }
    }

    /// @dev Reserve accrual rounds up per perp; maker allocations and reserve realization round down.
    /// @param feePerPerpX96 The elapsed total fee per perp atom, scaled by 2^96.
    /// @param oi The taker open interest to evaluate.
    /// @param capacity The closing capacity for the same side, in perp atoms.
    /// @return makerReward The maker reward in USDC decimals, rounded down.
    /// @return reservePerPerpX96 The reserve fee per perp atom, scaled by 2^96 and rounded up.
    function split(uint256 feePerPerpX96, uint128 oi, uint128 capacity)
        internal
        pure
        returns (uint256 makerReward, uint256 reservePerPerpX96)
    {
        if (oi == 0) return (0, 0);
        uint256 eligible = uint256(oi).min(capacity);
        reservePerPerpX96 = feePerPerpX96.fullMulDivUp(oi - eligible, oi);
        makerReward = (feePerPerpX96 - reservePerPerpX96).fullMulDiv(oi, Q96);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                      RESERVE
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Calculates the taker's reserve-directed utilization payments, rounding down.
    /// @param cumls The market cumulatives used for settlement.
    /// @param perpDelta The signed perp amount; positive is long and negative is short.
    /// @param taker The side-specific utilization checkpoints.
    /// @return The reserve-directed payment in USDC decimals.
    function reserveAccrued(Cumulatives memory cumls, Taker memory taker, int128 perpDelta)
        internal
        pure
        returns (uint256)
    {
        if (perpDelta > 0) {
            return uint256(uint128(perpDelta))
                .fullMulDiv(cumls.longReserveUtilPaymentsX96 - taker.lastReserveUtilPaymentsX96, Q96);
        }
        if (perpDelta < 0) {
            return uint256(-int256(perpDelta))
                .fullMulDiv(cumls.shortReserveUtilPaymentsX96 - taker.lastReserveUtilPaymentsX96, Q96);
        }
        return 0;
    }

    /*//////////////////////////////////////////////////////////////////////////
                                      PRIVATE
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Advances the memory cursor through one segment and records any crossed tick without writing pool or market state.
    /// @param poolId The market's Uniswap V4 pool ID.
    /// @param cursor The virtual traversal's current price, tick, and liquidity.
    /// @param bound The traversal's terminal square root price, scaled by 2^96.
    /// @param down Whether to traverse toward lower prices.
    /// @param bitmap The memory cache of the last pool bitmap word read.
    /// @return segment The traversed segment and its X64 closing capacity.
    function _advance(PoolId poolId, Cursor memory cursor, uint160 bound, bool down, BitmapCache memory bitmap)
        private
        view
        returns (Segment memory segment)
    {
        (int24 nextTick, bool initialized) =
            PerpAmmLogic.nextInitializedTickWithinOneWord(poolId, cursor.tick, down, bitmap);
        uint160 nextPrice = TickMath.getSqrtPriceAtTick(nextTick);
        uint160 end = down ? uint160(uint256(nextPrice).max(bound)) : uint160(uint256(nextPrice).min(bound));
        segment.lower = down ? end : cursor.price;
        segment.upper = down ? cursor.price : end;
        segment.liquidity = cursor.liquidity;
        if (segment.liquidity != 0 && segment.lower != segment.upper) {
            segment.capacityX64 = PerpAmmLogic.getAmount0X64(segment.lower, segment.upper, segment.liquidity);
        }
        if (end == nextPrice) {
            segment.tick = nextTick;
            segment.crossed = initialized;
            if (initialized && end != bound) {
                (, int128 net) = StateLibrary.getTickLiquidity(POOL_MANAGER, poolId, nextTick);
                cursor.liquidity = LiquidityMath.addDelta(cursor.liquidity, down ? -net : net);
            }
            cursor.tick = down ? nextTick - 1 : nextTick;
        }
        cursor.price = end;
    }

    /// @dev Sums X64 closing capacity to the bound without constructing segment records.
    /// @param poolId The market's Uniswap V4 pool ID.
    /// @param bound The traversal's terminal square root price, scaled by 2^96.
    /// @param down Whether to traverse toward lower prices.
    /// @param cursor The virtual traversal's current price, tick, and liquidity.
    /// @param bitmap The memory cache of the last pool bitmap word read.
    /// @return totalX64 The summed closing capacity, scaled by 2^64.
    function _capacity(PoolId poolId, uint160 bound, bool down, Cursor memory cursor, BitmapCache memory bitmap)
        private
        view
        returns (uint256 totalX64)
    {
        // Capacity only needs the sum. Keep this walk scalar: fee allocation also needs the
        // individual Segment records, but constructing them here adds memory work at every tick.
        uint160 price = cursor.price;
        int24 tick = cursor.tick;
        uint128 liquidity = cursor.liquidity;
        while (down ? price > bound : price < bound) {
            (int24 nextTick, bool initialized) =
                PerpAmmLogic.nextInitializedTickWithinOneWord(poolId, tick, down, bitmap);
            uint160 nextPrice = TickMath.getSqrtPriceAtTick(nextTick);
            uint160 end = down ? uint160(uint256(nextPrice).max(bound)) : uint160(uint256(nextPrice).min(bound));
            if (liquidity != 0 && price != end) {
                totalX64 += down
                    ? PerpAmmLogic.getAmount0X64(end, price, liquidity)
                    : PerpAmmLogic.getAmount0X64(price, end, liquidity);
            }
            if (end == bound) break;
            if (initialized) {
                (, int128 net) = StateLibrary.getTickLiquidity(POOL_MANAGER, poolId, nextTick);
                liquidity = LiquidityMath.addDelta(liquidity, down ? -net : net);
            }
            tick = down ? nextTick - 1 : nextTick;
            price = end;
        }
    }

    /// @dev Collects capacity and segments together, preserving the original per-segment rounding.
    /// @param poolId The market's Uniswap V4 pool ID.
    /// @param bound The traversal's terminal square root price, scaled by 2^96.
    /// @param down Whether to traverse toward lower prices.
    /// @return head The in-memory pointer to the reverse-linked traversal steps; zero means empty.
    /// @return totalX64 The summed closing capacity, scaled by 2^64.
    function _walk(PoolId poolId, uint160 bound, bool down) private view returns (uint256 head, uint256 totalX64) {
        Cursor memory cursor = _cursor(poolId);
        BitmapCache memory bitmap;
        while (down ? cursor.price > bound : cursor.price < bound) {
            Segment memory segment = _advance(poolId, cursor, bound, down, bitmap);
            totalX64 += segment.capacityX64;
            Step memory step = Step(segment, head);
            // The list holds pointers to Solidity-allocated structs for this call only. No pointer
            // crosses a call boundary or aliases scratch space, and allocations are never rewound.
            assembly ("memory-safe") {
                head := step
            }
        }
    }

    /// @dev Reads the pool state used to start a virtual traversal.
    /// @param poolId The market's Uniswap V4 pool ID.
    /// @return cursor The current pool price, tick, and active liquidity.
    function _cursor(PoolId poolId) private view returns (Cursor memory cursor) {
        (cursor.price, cursor.tick,,) = StateLibrary.getSlot0(POOL_MANAGER, poolId);
        cursor.liquidity = StateLibrary.getLiquidity(POOL_MANAGER, poolId);
    }

    /// @dev Distributes a utilization reward through fee growth on eligible segments without mutating the pool.
    /// @param s The market storage to update.
    /// @param poolId The market's Uniswap V4 pool ID.
    /// @param bound The traversal's terminal square root price, scaled by 2^96.
    /// @param down Whether to traverse toward lower prices.
    /// @param reward The USDC reward allocated across eligible closing capacity.
    function _distribute(PerpStorage storage s, PoolId poolId, uint160 bound, bool down, uint256 reward) private {
        (uint256 head, uint256 totalX64) = _walk(poolId, bound, down);
        if (totalX64 == 0) return;
        uint256 growth;
        while (head != 0) {
            Step memory step;
            assembly ("memory-safe") {
                step := head
            }
            Segment memory segment = step.segment;
            // LP fee growth wraps by design, as in Uniswap; only deltas are meaningful.
            unchecked {
                // Crossing out and back transforms outside O into O + (totalGrowth - prefixGrowth).
                // Walking the cached steps backward gives that suffix directly, with one write per tick.
                if (segment.crossed && growth != 0) s.ticks[segment.tick].lpFeeGrowthOutsideX128 += growth;
                growth += _growth(segment, reward, totalX64);
            }
            head = step.previous;
        }
        unchecked {
            s.cumls.lpFeeGrowthGlobalX128 += growth;
        }
    }

    /// @dev Converts a segment's capacity-weighted reward to X128 fee growth, rounding down.
    /// @param segment The constant-liquidity segment to evaluate.
    /// @param reward The USDC reward allocated across eligible closing capacity.
    /// @param totalX64 The total eligible closing capacity, scaled by 2^64.
    /// @return The segment fee growth, scaled by 2^128.
    function _growth(Segment memory segment, uint256 reward, uint256 totalX64) private pure returns (uint256) {
        if (segment.liquidity == 0 || segment.capacityX64 == 0) return 0;
        return reward.fullMulDiv(segment.capacityX64, totalX64).fullMulDiv(Q128, segment.liquidity);
    }

    /// @dev Tests whether a square root price lies inside the cached band, including both boundaries.
    /// @param price The square root price to test, scaled by 2^96.
    /// @param band The cached utilization square root price bounds.
    /// @return Whether the price is within the band.
    function _inside(uint160 price, UtilizationBand memory band) private pure returns (bool) {
        return band.lower < band.upper && price >= band.lower && price <= band.upper;
    }

    /// @dev Previews utilization fee growth allocated inside the requested maker range.
    /// @param poolId The market's Uniswap V4 pool ID.
    /// @param bound The traversal's terminal square root price, scaled by 2^96.
    /// @param down Whether to traverse toward lower prices.
    /// @param reward The USDC reward allocated across eligible closing capacity.
    /// @param lower The lower square root price, scaled by 2^96.
    /// @param upper The upper square root price, scaled by 2^96.
    /// @return growth The additional fee growth inside the maker range, scaled by 2^128.
    function _preview(PoolId poolId, uint160 bound, bool down, uint256 reward, uint160 lower, uint160 upper)
        private
        view
        returns (uint256 growth)
    {
        if (reward == 0) return 0;
        BitmapCache memory bitmap;
        uint256 totalX64 = _capacity(poolId, bound, down, _cursor(poolId), bitmap);
        if (totalX64 == 0) return 0;
        Cursor memory cursor = _cursor(poolId);
        while (down ? cursor.price > bound : cursor.price < bound) {
            Segment memory segment = _advance(poolId, cursor, bound, down, bitmap);
            if (segment.lower >= lower && segment.upper <= upper) {
                // LP fee growth wraps by design, as in Uniswap; only deltas are meaningful.
                unchecked {
                    growth += _growth(segment, reward, totalX64);
                }
            }
        }
    }
}
