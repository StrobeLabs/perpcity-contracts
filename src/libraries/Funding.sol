// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {INTERVAL, INT_Q96, UINT_Q96} from "./Constants.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {BitMath} from "@uniswap/v4-core/src/libraries/BitMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";

// This library's logic was largely inspired by Perp V2

/// @title Funding
/// @notice Library for calculating funding
library Funding {
    using SafeCastLib for *;
    using FixedPointMathLib for *;

    /// @notice State that must be stored by contracts using this library
    /// @param lastCumlFundingUpdate The timestamp of the last update to cumlFundingX96 & cumlFundingDivSqrtPX96
    /// @param fundingPerSecondX96 The funding owed per position size per second, scaled by 2^96. If positive, it means
    /// that longs pay shorts. If negative, it means that shorts pay longs
    /// @param cumlFundingX96 Cumulative funding per position size since market creation. i.e. This is the amount that a
    /// size 1 perp long position would pay in funding if opened at market creation. Σ(fundingPerSecondX96 * Δt)
    /// @param cumlFundingDivSqrtPX96 Cumulative funding divided by sqrt mark price since market creation. It is similar
    /// to cumlFundingX96 but divided by sqrt price at the time of update. Σ(fundingPerSecondX96 * Δt / sqrtPriceX96)
    /// @param ticks A mapping of ticks which mimicks the perp's corresponding Uniswap pool's ticks but instead holds
    /// information that helps calculate cumulative funding between certain tick ranges
    struct State {
        uint32 lastCumlFundingUpdate;
        int256 fundingPerSecondX96;
        int256 cumlFundingX96;
        int256 cumlFundingDivSqrtPX96;
        mapping(int24 => TickInfo) ticks;
    }

    /// @notice Information about a tick that helps calculate cumulative funding between certain tick ranges
    /// @dev We assume all cumulative funding updates before a tick was initialized happened below it. For example,
    /// if tick 0 was initialized when global state.cumlFundingX96 was 100, then we assume cumlFundingX96 grew
    // from 0 to 100 below tick 0.
    /// @param cumlFundingOppX96 Cumulative funding if only updates on the opposite side of a tick were counted. For
    /// example, if this is tick 0 and the current tick is 100, then it represents cumulative funding below tick 0. If
    /// current tick was -100, then it represents cumulative funding above tick 0. Cumulative funding on the same side
    /// as the current tick can be calculated with state.cumlFundingX96 - cumlFundingOppX96
    /// @param cumlFundingDivSqrtPOppX96 Cumulative funding divided by sqrt price if only updates on the opposite side
    /// of a tick were counted. For example, if this is tick 0 and the current tick is 100, then it represents
    /// cumlFundingDivSqrtP below tick 0. If current tick was -100, then it represents cumlFundingDivSqrtP above tick 0.
    /// cumlFundingDivSqrtP on the same side as the current tick can be calculated with
    /// state.cumlFundingDivSqrtPX96 - cumlFundingDivSqrtPOppX96
    struct TickInfo {
        int256 cumlFundingOppX96;
        int256 cumlFundingDivSqrtPOppX96;
    }

    /// @notice Updates the cumulative funding and cumulative funding divided by sqrt price values to account for
    /// funding accrued since the last update
    /// @dev This should be called before prices change and before updateFundingPerSecond() is called because funding
    /// per second was some value since the last update and that value should be used for the time passed since then
    /// @param fundingState The calling contract's funding state
    /// @param sqrtPriceX96 The current sqrt price
    function updateCumlFunding(State storage fundingState, uint160 sqrtPriceX96) internal {
        int256 timeSinceLastUpdate = (block.timestamp - fundingState.lastCumlFundingUpdate).toInt256();
        fundingState.lastCumlFundingUpdate = block.timestamp.toUint32();

        // funding accrued is funding per second * number of seconds passed
        int256 fundingAccruedX96 = fundingState.fundingPerSecondX96 * timeSinceLastUpdate;
        fundingState.cumlFundingX96 += fundingAccruedX96;

        // cumlFundingDivSqrtPX96 update = funding accrued / √markPrice
        fundingState.cumlFundingDivSqrtPX96 += fullMulDivSigned(fundingAccruedX96, INT_Q96, sqrtPriceX96);
    }

    function updateFundingPerSecond(State storage state, uint256 emaMarkX96, uint256 emaIndexX96) internal {
        int256 fundingPerIntervalX96 = emaMarkX96.toInt256() - emaIndexX96.toInt256();

        // funding per second is (funding per interval / seconds in an interval)
        state.fundingPerSecondX96 = fundingPerIntervalX96 / INTERVAL.toInt256();
    }

    /// @notice Initializes a specified tick in State.ticks
    /// @dev Call this when a maker position is opened (non-zero liquidity) and the ticks defining the range have not
    /// been initialized yet. We assume all cumulative funding updates before a tick was initialized happened below it.
    /// @param state The calling contract's funding state
    /// @param tick The tick to initialize
    /// @param currentTick The perp's current tick
    function initTick(State storage state, int24 tick, int24 currentTick) internal {
        // If tick is less than or equal to the current tick, we set its values to the global cumulative funding values
        // to match the assumption that all cumulative funding updates happened below a newly initialized tick.
        if (tick <= currentTick) {
            state.ticks[tick].cumlFundingOppX96 = state.cumlFundingX96;
            state.ticks[tick].cumlFundingDivSqrtPOppX96 = state.cumlFundingDivSqrtPX96;
        }
        // otherwise, the tick's values are kept zeroed to represent 0 growth above the tick
    }

    /// @notice Crosses a tick in State.ticks and updates its values to keep track of cumulative funding opposite to it
    /// @param state The calling contract's funding state
    /// @param tickCrossed The tick to cross
    function crossTick(State storage state, int24 tickCrossed) internal {
        TickInfo storage tick = state.ticks[tickCrossed];

        // Each value is updated as: current cumulative - stored cumulative outside
        // This flip recalculates the tick’s cumulative funding by subtracting growth that occurred
        // on the side just crossed into, so the stored value continues to represent cumulative funding
        // on the opposite side (which has now switched).
        tick.cumlFundingOppX96 = state.cumlFundingX96 - tick.cumlFundingOppX96;
        tick.cumlFundingDivSqrtPOppX96 = state.cumlFundingDivSqrtPX96 - tick.cumlFundingDivSqrtPOppX96;
    }

    /// @notice Crosses all initialized ticks from a starting tick to an ending tick
    /// @dev Call this when sqrt price moves. Starting tick is assumed to already have been crossed, so it wont be
    /// crossed again. Ending tick will be crossed
    /// @param state The calling contract's funding state
    /// @param poolManager The pool manager
    /// @param poolId The pool id
    /// @param startingTick The starting tick
    /// @param endingTick The ending tick
    function crossTicks(
        State storage state,
        IPoolManager poolManager,
        PoolId poolId,
        int24 startingTick,
        int24 endingTick,
        int24 tickSpacing,
        bool zeroForOne
    ) internal {
        // nextInitializedTickWithinOneWord returns ticks less than OR EQUAL to tick passed in, so we decrement to
        // move past starting tick if going downward to avoid duplicate crossing
        int24 tick = zeroForOne ? startingTick - 1 : startingTick;
        bool isInitialized;

        while (true) {
            (tick, isInitialized) = nextInitializedTickWithinOneWord(poolManager, poolId, tick, tickSpacing, zeroForOne);

            if (zeroForOne ? tick < endingTick : tick > endingTick) {
                // we've passed the ending tick, so we break
                break;
            } else {
                // else we haven't passed the ending tick yet, so we cross the tick
                if (isInitialized) crossTick(state, tick);
                // if going downward, we decrement to move past the tick so we don't cross it again
                if (zeroForOne) tick--;
            }
        }
    }

    /// @notice Clears a tick in State.ticks
    /// @dev Call this when a maker position is closed (zero liquidity) and the ticks defining the range are not
    /// used by any other maker positions
    /// @param state The calling contract's funding state
    /// @param tick The tick to clear
    function clear(State storage state, int24 tick) internal {
        delete state.ticks[tick];
    }

    /// @notice Calculates cumulative funding between particular ranges
    /// @param state The calling contract's funding state
    /// @param lowerTick The lower tick of the range
    /// @param upperTick The upper tick of the range
    /// @param currentTick The perp's current tick
    /// @return cumlFundingBelowX96 Cumulative funding if updates were only counted below the lower tick
    /// @return cumlFundingWithinX96 Cumulative funding if updates were only counted within the range
    /// @return cumlFundingDivSqrtPWithinX96 Cuml funding / sqrt price if updates were only counted within the range
    function cumlFundingRanges(State storage state, int24 lowerTick, int24 upperTick, int24 currentTick)
        internal
        view
        returns (int256 cumlFundingBelowX96, int256 cumlFundingWithinX96, int256 cumlFundingDivSqrtPWithinX96)
    {
        TickInfo storage tickLower = state.ticks[lowerTick];
        TickInfo storage tickUpper = state.ticks[upperTick];

        int256 cumlFundingDivSqrtPBelowLowerX96; // cumlFundingDivSqrtPX96 below lower tick
        int256 cumlFundingBelowUpperX96; // cumlFundingX96 below upper tick
        int256 cumlFundingDivSqrtPBelowUpperX96; // cumlFundingDivSqrtPX96 below upper tick

        if (currentTick >= lowerTick) {
            // if current tick above lowertick, then stored values represent cumulative funding below it
            cumlFundingBelowX96 = tickLower.cumlFundingOppX96;
            cumlFundingDivSqrtPBelowLowerX96 = tickLower.cumlFundingDivSqrtPOppX96;
        } else {
            // otherwise, we derive cumulative funding on the same side of the lower tick by taking the current global
            // cumulative and subtracting updates that happened above it
            cumlFundingBelowX96 = state.cumlFundingX96 - tickLower.cumlFundingOppX96;
            cumlFundingDivSqrtPBelowLowerX96 = state.cumlFundingDivSqrtPX96 - tickLower.cumlFundingDivSqrtPOppX96;
        }

        if (currentTick >= upperTick) {
            // if current tick above upper tick, then stored values represent cumulative funding below it
            cumlFundingBelowUpperX96 = tickUpper.cumlFundingOppX96;
            cumlFundingDivSqrtPBelowUpperX96 = tickUpper.cumlFundingDivSqrtPOppX96;
        } else {
            // otherwise, we derive cumulative funding on the same side of the upper tick by taking the current global
            // cumulative and subtracting updates that happened above it
            cumlFundingBelowUpperX96 = state.cumlFundingX96 - tickUpper.cumlFundingOppX96;
            cumlFundingDivSqrtPBelowUpperX96 = state.cumlFundingDivSqrtPX96 - tickUpper.cumlFundingDivSqrtPOppX96;
        }

        // we can take cumulative funding below the upper tick and subtract the cumulative funding below the lower tick
        // to get the cumulative funding only within the range
        cumlFundingWithinX96 = cumlFundingBelowUpperX96 - cumlFundingBelowX96;
        cumlFundingDivSqrtPWithinX96 = cumlFundingDivSqrtPBelowUpperX96 - cumlFundingDivSqrtPBelowLowerX96;
    }

    /// @notice Calculates the funding component for a maker’s remaining inventory, as if their held perps contributed
    /// to position size. Makers aren’t directionally exposed until trades move their balance beyond the initial
    /// inventory (e.g., if starting with 10 perps: 10 → 11 perps = short, or 10 → 9 perps = long, but 10 = no size).
    /// @dev No funding is accrued from a maker's inventory when the price is above the maker's range since their
    /// entire holdings are converted to usd (must hold usd to serve downward price moves)
    /// @param state The calling contract's funding state
    /// @param currentTick The perp's current tick
    /// @return funding The funding component for the maker position
    function makerInventoryFunding(State storage state, int24 tickLower, int24 tickUpper, int24 currentTick, uint128 liquidity, int256 entryCumlFundingBelowX96, int256 entryCumlFundingDivSqrtPWithinX96, int256 entryCumlFundingWithinX96)
        internal
        view
        returns (int256)
    {
        uint160 sqrtLowerX96 = TickMath.getSqrtPriceAtTick(tickLower);
        uint160 sqrtUpperX96 = TickMath.getSqrtPriceAtTick(tickUpper);

        (int256 cumlFundingBelowX96, int256 cumlFundingWithinX96, int256 cumlFundingDivSqrtPWithinX96) =
            cumlFundingRanges(state, tickLower, tickUpper, currentTick);

        // Calculating funding below the maker's range:
        // get the amount of perps held by the maker when price is below the maker's range. Recall that makers sell off
        // usd and buy perps for downward price moves, so they hold their max perp amount when price is below the range
        uint256 perpAmtBelow = LiquidityAmounts.getAmount0ForLiquidity(sqrtLowerX96, sqrtUpperX96, liquidity);

        // calculate funding accrued per perp held while price was below the range since entry and multiply by the
        // number of perps held by this position when price is below range
        int256 deltaCumlFundingBelowX96 = cumlFundingBelowX96 - entryCumlFundingBelowX96;
        int256 fundingBelow = fullMulDivSigned(perpAmtBelow.toInt256(), deltaCumlFundingBelowX96, UINT_Q96);

        // Calculating funding within the maker's range:
        // recall that liquidity * (1 / √mark — 1 / √upper) is the amount of perp contracts held by the maker when
        // price = mark. We must multiply this by the funding accrued per perp since entry (delta cumulatives) to get
        // the funding owed while price was within the range: liquidity * funding * (1 / √mark — 1 / √upper). This
        // can be represented as liquidity * (funding / √mark — funding / √upper)

        // Ignoring liquidity, first part of the second term (funding / √mark) is just ΔcumlFundingDivSqrtPWithinX96
        int256 fundingDivSqrtMarkX96 = cumlFundingDivSqrtPWithinX96 - entryCumlFundingDivSqrtPWithinX96;

        // For the second term, since sqrt upper is constant, we can take ΔcumlFundingWithinX96 and divide by sqrt upper
        int256 deltaCumlFundingWithinX96 = cumlFundingWithinX96 - entryCumlFundingWithinX96;
        int256 fundingDivSqrtUpperX96 = fullMulDivSigned(deltaCumlFundingWithinX96, INT_Q96, sqrtUpperX96);

        // (1 / √mark — 1 / √upper)
        int256 rangeComponentX96 = fundingDivSqrtMarkX96 - fundingDivSqrtUpperX96;

        // liquidity * (1 / √mark — 1 / √upper)
        int256 fundingWithin = fullMulDivSigned(liquidity.toInt256(), rangeComponentX96, UINT_Q96);

        return fundingBelow + fundingWithin;
    }

    /// @notice Calculates the funding payment of an open maker or taker position
    /// @dev This should be called after updateCumlFunding() to account for the time passed since the last update. If
    /// `payment` is positive, then that amount is paid by the holder. If negative, that amount is sent to the holder.
    function payment(State storage state, int256 entryPerpDelta, int256 entryCumlFundingX96, uint128 liquidity, int24 currentTick, int24 tickLower, int24 tickUpper, int256 entryCumlFundingBelowX96, int256 entryCumlFundingDivSqrtPWithinX96, int256 entryCumlFundingWithinX96) internal view returns (int256) {
        // the base funding payment is the position size * funding accrued per perp since entry. Perp delta is negative
        // if short, so payment's signage is corrected. Maker perp delta will always be <=0 since perps are sent in
        int256 funding = fullMulDivSigned(entryPerpDelta, state.cumlFundingX96 - entryCumlFundingX96, UINT_Q96);
        // if maker, we calculate funding using the amount of perps sent / received over time as position size
        // i.e. (funding for a maker's remaining inventory over time - funding for starting inventory (payment is <= 0))
        if (liquidity > 0) funding += makerInventoryFunding(state, tickLower, tickUpper, currentTick, liquidity, entryCumlFundingBelowX96, entryCumlFundingDivSqrtPWithinX96, entryCumlFundingWithinX96);
        return funding;
    }

    /// @notice Returns `floor(x * y / d)` where `x` and `y` are signed integers and `d` is an unsigned integer
    /// @dev This function uses FixedPointMathLib.mulDiv. This function reverts if `x * y` overflows, or `d` is zero.
    /// @param a The first signed integer
    /// @param b The second signed integer
    /// @param denominator The denominator
    /// @return result The result of the multiplication and division
    function mulDivSigned(int256 a, int256 b, uint256 denominator) internal pure returns (int256 result) {
        // convert the signed integers to unsigned while keeping track of the resulting sign after multiplication
        uint256 unsignedA = FixedPointMathLib.abs(a);
        uint256 unsignedB = FixedPointMathLib.abs(b);
        bool negative = ((a < 0 && b > 0) || (a > 0 && b < 0)) ? true : false;

        // use mulDiv to calculate absolute value of the result, then convert back to a signed integer and add signage
        uint256 unsignedResult = FixedPointMathLib.mulDiv(unsignedA, unsignedB, denominator);
        return negative ? -SafeCastLib.toInt256(unsignedResult) : SafeCastLib.toInt256(unsignedResult);
    }

    /// @notice Returns `floor(x * y / d)` where `x` and `y` are signed integers and `d` is an unsigned integer
    /// @dev This function uses FixedPointMathLib.fullMulDiv. This function reverts if `d` is zero.
    /// @param a The first signed integer
    /// @param b The second signed integer
    /// @param denominator The denominator
    /// @return result The result of the multiplication and division
    function fullMulDivSigned(int256 a, int256 b, uint256 denominator) internal pure returns (int256 result) {
        // convert the signed integers to unsigned while keeping track of the resulting sign after multiplication
        uint256 unsignedA = FixedPointMathLib.abs(a);
        uint256 unsignedB = FixedPointMathLib.abs(b);
        bool negative = ((a < 0 && b > 0) || (a > 0 && b < 0)) ? true : false;

        // use fullMulDiv to calculate absolute value of result, then convert back to a signed integer and add signage
        uint256 unsignedResult = FixedPointMathLib.fullMulDiv(unsignedA, unsignedB, denominator);
        return negative ? -SafeCastLib.toInt256(unsignedResult) : SafeCastLib.toInt256(unsignedResult);
    }

    /// @notice Returns the next initialized tick contained in the same word (or adjacent word) as the tick that is
    /// either
    /// to the left (less than or equal to) or right (greater than) of the given tick
    /// @param tick The starting tick
    /// @param tickSpacing The spacing between usable ticks
    /// @param lte Whether to search for the next initialized tick to the left (less than or equal to the starting tick)
    /// @return next The next initialized or uninitialized tick up to 256 ticks away from the current tick
    /// @return initialized Whether the next tick is initialized, as the function only searches within up to 256 ticks
    function nextInitializedTickWithinOneWord(
        IPoolManager poolManager,
        PoolId poolId,
        int24 tick,
        int24 tickSpacing,
        bool lte
    ) internal view returns (int24 next, bool initialized) {
        unchecked {
            int24 compressed = compress(tick, tickSpacing);

            if (lte) {
                (int16 wordPos, uint8 bitPos) = position(compressed);
                // all the 1s at or to the right of the current bitPos
                uint256 mask = type(uint256).max >> (uint256(type(uint8).max) - bitPos);
                uint256 masked = StateLibrary.getTickBitmap(poolManager, poolId, wordPos) & mask;

                // if there are no initialized ticks to the right of or at the current tick, return rightmost in the
                // word
                initialized = masked != 0;
                // overflow/underflow is possible, but prevented externally by limiting both tickSpacing and tick
                next = initialized
                    ? (compressed - int24(uint24(bitPos - BitMath.mostSignificantBit(masked)))) * tickSpacing
                    : (compressed - int24(uint24(bitPos))) * tickSpacing;
            } else {
                // start from the word of the next tick, since the current tick state doesn't matter
                (int16 wordPos, uint8 bitPos) = position(++compressed);
                // all the 1s at or to the left of the bitPos
                uint256 mask = ~((1 << bitPos) - 1);
                uint256 masked = StateLibrary.getTickBitmap(poolManager, poolId, wordPos) & mask;

                // if there are no initialized ticks to the left of the current tick, return leftmost in the word
                initialized = masked != 0;
                // overflow/underflow is possible, but prevented externally by limiting both tickSpacing and tick
                next = initialized
                    ? (compressed + int24(uint24(BitMath.leastSignificantBit(masked) - bitPos))) * tickSpacing
                    : (compressed + int24(uint24(type(uint8).max - bitPos))) * tickSpacing;
            }
        }
    }

    function compress(int24 tick, int24 tickSpacing) internal pure returns (int24 compressed) {
        // compressed = tick / tickSpacing;
        // if (tick < 0 && tick % tickSpacing != 0) compressed--;
        assembly ("memory-safe") {
            tick := signextend(2, tick)
            tickSpacing := signextend(2, tickSpacing)
            compressed := sub(
                sdiv(tick, tickSpacing),
                // if (tick < 0 && tick % tickSpacing != 0) then tick % tickSpacing < 0, vice versa
                slt(smod(tick, tickSpacing), 0)
            )
        }
    }

    /// @notice Computes the position in the mapping where the initialized bit for a tick lives
    /// @param tick The tick for which to compute the position
    /// @return wordPos The key in the mapping containing the word in which the bit is stored
    /// @return bitPos The bit position in the word where the flag is stored
    function position(int24 tick) internal pure returns (int16 wordPos, uint8 bitPos) {
        assembly ("memory-safe") {
            // signed arithmetic shift right
            wordPos := sar(8, signextend(2, tick))
            bitPos := and(tick, 0xff)
        }
    }
}
