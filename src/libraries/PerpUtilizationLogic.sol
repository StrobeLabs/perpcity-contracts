// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerp} from "../interfaces/IPerp.sol";
import {MAX_SQRT_PRICE_X96, MIN_SQRT_PRICE_X96, POOL_MANAGER, Q128, Q96, TICK_SPACING} from "./Constants.sol";
import {
    Capacity,
    Cumulatives,
    Cursor,
    Maker,
    PerpStorage,
    PricePair,
    Segment,
    Taker,
    UtilizationBand
} from "./Structs.sol";
import {PerpTickLogic} from "./PerpTickLogic.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {LiquidityMath} from "@uniswap/v4-core/src/libraries/LiquidityMath.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";

/// @dev Strict-band closing capacity and virtual fee-only tick traversal.
library PerpUtilizationLogic {
    using FixedPointMathLib for uint256;
    using SafeCastLib for uint256;

    /*//////////////////////////////////////////////////////////////////////////
                                   BAND REFRESH
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Caches the strict band and current closing capacity for the next fee period.
    function refresh(PerpStorage storage s, PoolId poolId, uint256 mark, PricePair memory spots, PricePair memory emas)
        external
    {
        (uint256 lower, uint256 upper) =
            s.modules.priceImpact.sqrtPriceBounds(spots.ammPrice, spots.index, emas.ammPrice, emas.index, mark);
        lower = lower.max(MIN_SQRT_PRICE_X96).min(MAX_SQRT_PRICE_X96);
        upper = upper.max(MIN_SQRT_PRICE_X96).min(MAX_SQRT_PRICE_X96);
        s.utilizationBand = UtilizationBand({lower: uint160(lower), upper: uint160(upper)});
        (uint160 price,,,) = StateLibrary.getSlot0(POOL_MANAGER, poolId);
        Capacity memory cap;
        if (_inside(price, s.utilizationBand)) {
            cap.long = (_capacity(poolId, uint160(lower), true) >> 64).toUint128();
            cap.short = (_capacity(poolId, uint160(upper), false) >> 64).toUint128();
        }
        s.cap = cap;
    }

    /*//////////////////////////////////////////////////////////////////////////
                                  FEE ALLOCATION
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Allocates the elapsed period's maker rewards without changing pool or funding state.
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

    /// @notice Returns unsettled long/short utilization fees for `maker`. These are disjoint from
    /// swap-LP earnings: `swapLpFees = combinedLpFees - longUtilFees - shortUtilFees`.
    function utilFeesAccrued(PerpStorage storage s, Maker memory maker, int24 currentTick)
        external
        view
        returns (uint256 longUtilFees, uint256 shortUtilFees)
    {
        (uint256 longInsideX128, uint256 shortInsideX128) =
            utilFeeGrowthInside(s, maker.tickLower, maker.tickUpper, currentTick);
        // Util fee growth wraps by design, as in Uniswap; only deltas are meaningful.
        unchecked {
            longUtilFees = (longInsideX128 - maker.lastLongUtilFeeGrowthInsideX128).fullMulDiv(maker.liquidity, Q128);
            shortUtilFees = (shortInsideX128 - maker.lastShortUtilFeeGrowthInsideX128).fullMulDiv(maker.liquidity, Q128);
        }
    }

    /// @notice Utilization-only fee growth inside a maker's tick range (long and short sides).
    function utilFeeGrowthInside(PerpStorage storage s, int24 lowerTick, int24 upperTick, int24 currentTick)
        public
        view
        returns (uint256 longInsideX128, uint256 shortInsideX128)
    {
        unchecked {
            longInsideX128 = _growthInside(
                s.cumls.longUtilFeeGrowthGlobalX128,
                s.ticks[lowerTick].longUtilFeeGrowthOutsideX128,
                s.ticks[upperTick].longUtilFeeGrowthOutsideX128,
                lowerTick,
                upperTick,
                currentTick
            );
            shortInsideX128 = _growthInside(
                s.cumls.shortUtilFeeGrowthGlobalX128,
                s.ticks[lowerTick].shortUtilFeeGrowthOutsideX128,
                s.ticks[upperTick].shortUtilFeeGrowthOutsideX128,
                lowerTick,
                upperTick,
                currentTick
            );
        }
    }

    /// @dev Reserve accrual rounds up per perp; maker allocations and reserve realization round down.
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

    function reserveAccrued(Cumulatives memory cumls, Taker memory taker, int128 perpDelta)
        internal
        pure
        returns (uint256)
    {
        if (perpDelta > 0) {
            return uint256(uint128(perpDelta))
                .fullMulDiv(cumls.longReserveUtilPaymentsX96 - taker.lastLongReserveUtilPaymentsX96, Q96);
        }
        if (perpDelta < 0) {
            return uint256(-int256(perpDelta))
                .fullMulDiv(cumls.shortReserveUtilPaymentsX96 - taker.lastShortReserveUtilPaymentsX96, Q96);
        }
        return 0;
    }

    /*//////////////////////////////////////////////////////////////////////////
                                      PRIVATE
    //////////////////////////////////////////////////////////////////////////*/

    function _advance(PoolId poolId, Cursor memory cursor, uint160 bound, bool down)
        private
        view
        returns (Segment memory segment)
    {
        (int24 nextTick, bool initialized) = PerpTickLogic.nextInitializedTickWithinOneWord(poolId, cursor.tick, down);
        uint160 nextPrice = TickMath.getSqrtPriceAtTick(nextTick);
        uint160 end = down ? uint160(uint256(nextPrice).max(bound)) : uint160(uint256(nextPrice).min(bound));
        segment.lower = down ? end : cursor.price;
        segment.upper = down ? cursor.price : end;
        segment.liquidity = cursor.liquidity;
        if (segment.liquidity != 0 && segment.lower != segment.upper) {
            segment.capacityX64 = PerpTickLogic.getAmount0X64(segment.lower, segment.upper, segment.liquidity);
        }
        if (end == nextPrice) {
            segment.tick = nextTick;
            segment.crossed = initialized;
            if (initialized) {
                (, int128 net) = StateLibrary.getTickLiquidity(POOL_MANAGER, poolId, nextTick);
                cursor.liquidity = LiquidityMath.addDelta(cursor.liquidity, down ? -net : net);
            }
            cursor.tick = down ? nextTick - 1 : nextTick;
        }
        cursor.price = end;
    }

    function _capacity(PoolId poolId, uint160 bound, bool down) private view returns (uint256 totalX64) {
        Cursor memory cursor = _cursor(poolId);
        while (down ? cursor.price > bound : cursor.price < bound) {
            Segment memory segment = _advance(poolId, cursor, bound, down);
            totalX64 += segment.capacityX64;
        }
    }

    function _cross(PerpStorage storage s, int24 tick) private {
        // LP fee growth wraps by design, as in Uniswap; only deltas are meaningful.
        unchecked {
            s.ticks[tick].lpFeeGrowthOutsideX128 = s.cumls.lpFeeGrowthGlobalX128 - s.ticks[tick].lpFeeGrowthOutsideX128;
            s.ticks[tick].longUtilFeeGrowthOutsideX128 =
                s.cumls.longUtilFeeGrowthGlobalX128 - s.ticks[tick].longUtilFeeGrowthOutsideX128;
            s.ticks[tick].shortUtilFeeGrowthOutsideX128 =
                s.cumls.shortUtilFeeGrowthGlobalX128 - s.ticks[tick].shortUtilFeeGrowthOutsideX128;
        }
    }

    function _cursor(PoolId poolId) private view returns (Cursor memory cursor) {
        (cursor.price, cursor.tick,,) = StateLibrary.getSlot0(POOL_MANAGER, poolId);
        cursor.liquidity = StateLibrary.getLiquidity(POOL_MANAGER, poolId);
    }

    function _distribute(PerpStorage storage s, PoolId poolId, uint160 bound, bool down, uint256 reward) private {
        uint256 totalX64 = _capacity(poolId, bound, down);
        if (totalX64 == 0) return;
        Cursor memory cursor = _cursor(poolId);
        int256 distance = int256(cursor.tick) - TickMath.getTickAtSqrtPrice(bound);
        uint256 count = uint256(distance < 0 ? -distance : distance) / uint24(TICK_SPACING) + 3;
        int24[] memory crossed = new int24[](count);
        count = 0;
        while (down ? cursor.price > bound : cursor.price < bound) {
            Segment memory segment = _advance(poolId, cursor, bound, down);
            // LP fee growth wraps by design, as in Uniswap; only deltas are meaningful.
            unchecked {
                uint256 growth = _growth(segment, reward, totalX64);
                s.cumls.lpFeeGrowthGlobalX128 += growth;
                if (down) s.cumls.longUtilFeeGrowthGlobalX128 += growth;
                else s.cumls.shortUtilFeeGrowthGlobalX128 += growth;
            }
            if (segment.crossed) {
                _cross(s, segment.tick);
                crossed[count++] = segment.tick;
            }
        }
        while (count != 0) _cross(s, crossed[--count]);
    }

    function _growth(Segment memory segment, uint256 reward, uint256 totalX64) private pure returns (uint256) {
        if (segment.liquidity == 0 || segment.capacityX64 == 0) return 0;
        return reward.fullMulDiv(segment.capacityX64, totalX64).fullMulDiv(Q128, segment.liquidity);
    }

    function _growthInside(
        uint256 globalX128,
        uint256 lowerOutsideX128,
        uint256 upperOutsideX128,
        int24 lowerTick,
        int24 upperTick,
        int24 currentTick
    ) private pure returns (uint256 insideX128) {
        unchecked {
            uint256 belowX128 = currentTick >= lowerTick ? lowerOutsideX128 : globalX128 - lowerOutsideX128;
            uint256 aboveX128 = currentTick < upperTick ? upperOutsideX128 : globalX128 - upperOutsideX128;
            insideX128 = globalX128 - belowX128 - aboveX128;
        }
    }

    function _inside(uint160 price, UtilizationBand memory band) private pure returns (bool) {
        return band.lower < band.upper && price >= band.lower && price <= band.upper;
    }

    function _preview(PoolId poolId, uint160 bound, bool down, uint256 reward, uint160 lower, uint160 upper)
        private
        view
        returns (uint256 growth)
    {
        if (reward == 0) return 0;
        uint256 totalX64 = _capacity(poolId, bound, down);
        if (totalX64 == 0) return 0;
        Cursor memory cursor = _cursor(poolId);
        while (down ? cursor.price > bound : cursor.price < bound) {
            Segment memory segment = _advance(poolId, cursor, bound, down);
            if (segment.lower >= lower && segment.upper <= upper) {
                // LP fee growth wraps by design, as in Uniswap; only deltas are meaningful.
                unchecked {
                    growth += _growth(segment, reward, totalX64);
                }
            }
        }
    }
}
