// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {BitMath} from "@uniswap/v4-core/src/libraries/BitMath.sol";
import {LiquidityMath} from "@uniswap/v4-core/src/libraries/LiquidityMath.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickBitmap} from "@uniswap/v4-core/src/libraries/TickBitmap.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {BalanceDelta as Delta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {FixedPointMathLib} from "solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "solady/src/utils/SafeCastLib.sol";

import {IPerp} from "../interfaces/IPerp.sol";
import {
    E6,
    MAX_SWAP_SQRT_PRICE,
    MIN_SWAP_SQRT_PRICE,
    MODIFY_LIQUIDITY,
    POOL_MANAGER,
    Q128,
    Q96_RES,
    SWAP,
    TICK_SPACING
} from "./Constants.sol";
import {Errors} from "./Errors.sol";
import {PerpFundingLogic} from "./PerpFundingLogic.sol";
import {
    BitmapCache,
    FeeFund,
    FeeQuote,
    PerpStorage,
    PhysicalCapacity,
    Snapshot,
    SolvencyState,
    SwapFeeTotals,
    SwapResult,
    TickInfo
} from "./Structs.sol";

/// @title PerpAmmLogic
/// @notice Executes pool operations and accounts for swap fees, tick crossings, and losses.
library PerpAmmLogic {
    using FixedPointMathLib for *;
    using SafeCastLib for *;

    /*//////////////////////////////////////////////////////////////////////////
                                LIQUIDITY AND SWAPS
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Changes the position's pool liquidity and returns principal deltas excluding native pool fees.
    function modifyLiquidity(uint256 posId, int24 tickLower, int24 tickUpper, int128 liquidityDelta)
        internal
        returns (Delta)
    {
        ModifyLiquidityParams memory params = ModifyLiquidityParams({
            tickLower: tickLower, tickUpper: tickUpper, liquidityDelta: liquidityDelta, salt: bytes32(posId)
        });
        bytes memory encodedDelta = POOL_MANAGER.unlock(abi.encode(MODIFY_LIQUIDITY, abi.encode(params)));
        (Delta totalDelta, Delta feeDelta) = abi.decode(encodedDelta, (Delta, Delta));

        return totalDelta - feeDelta;
    }

    /// @dev Buys perps for positive perpDelta and sells for negative. Requires a full fill except for ledger-only
    /// dust on a terminal short liquidation.
    function swap(PerpStorage storage s, PoolId poolId, int256 perpDelta, Snapshot memory snap, bool terminal)
        external
        returns (SwapResult memory sr)
    {
        if (perpDelta == 0) {
            return SwapResult({
                delta: Delta.wrap(0),
                ammPrice: snap.spots.ammPrice,
                totalFeeAmt: 0,
                lpFeeAmt: 0,
                protocolFeeAmt: 0,
                creatorFeeAmt: 0,
                insuranceFeeAmt: 0,
                feeFundFeeAmt: 0
            });
        }

        bool zfo = perpDelta < 0;
        uint128 startingLiquidity = StateLibrary.getLiquidity(POOL_MANAGER, poolId);

        (uint256 sqrtMin, uint256 sqrtMax) = s.modules.priceImpact
            .sqrtPriceBounds(snap.spots.ammPrice, snap.spots.index, snap.emas.ammPrice, snap.emas.index, snap.markPrice);
        // Relax whichever side excludes the pre-swap price. A mark move, a tightened bound, or a market created
        // away from the index can strand the AMM outside the band, and only movement toward the mark stays open;
        // inside the band this is a no-op. snap.sqrtAmmPrice is the pool's exact pre-swap value, where the truncated
        // snap.spots.ammPrice would round one price atom low and reject swaps that do not move the price.
        if (sqrtMin > snap.sqrtAmmPrice) sqrtMin = snap.sqrtAmmPrice;
        if (sqrtMax < snap.sqrtAmmPrice) sqrtMax = snap.sqrtAmmPrice;

        // Price limits are clamped to the allowed maker tick band so the pool can never rest where
        // every allowed range is inactive (currentTick == MAX_TICK strands buys until a sell
        // re-enters the band). Swaps needing liquidity beyond the band stop at the limit and fail
        // the all-or-nothing fill check below; a swap starting exactly at a limit is rejected by
        // the pool's own price-limit validation instead. A terminal short close stops at the top
        // of the in-band book, skipping the pool if nothing is left there.
        uint160 sqrtPriceLimit = zfo ? MIN_SWAP_SQRT_PRICE : MAX_SWAP_SQRT_PRICE;
        bool mayFallShort = terminal && !zfo;
        if (mayFallShort) {
            sqrtPriceLimit = _topOfBook(
                poolId,
                snap.tick,
                snap.sqrtAmmPrice,
                startingLiquidity,
                uint160(sqrtMax.min(sqrtPriceLimit)),
                uint256(perpDelta)
            );
        }
        if (!mayFallShort || sqrtPriceLimit > snap.sqrtAmmPrice) {
            SwapParams memory params =
                SwapParams({zeroForOne: zfo, amountSpecified: perpDelta, sqrtPriceLimitX96: sqrtPriceLimit});
            bytes memory encodedDelta = POOL_MANAGER.unlock(abi.encode(SWAP, abi.encode(params)));
            sr.delta = abi.decode(encodedDelta, (Delta));
        }

        bool shortfall = sr.delta.amount0() != perpDelta;
        require(!shortfall || mayFallShort, Errors.InsufficientLiquidityToFill());
        rotatePhysicalCapacity(s, perpDelta, sr.delta.amount0());

        int24 tick;
        uint160 sqrtAmmPrice;
        (tick, sqrtAmmPrice, sr.ammPrice) = _poolState(poolId);
        require(sqrtAmmPrice >= sqrtMin && sqrtAmmPrice <= sqrtMax, Errors.PriceImpactTooHigh());

        SwapFeeTotals memory feeTotals =
            _crossTicksAndAccrueSwapFees(s, poolId, snap, tick, sqrtAmmPrice, zfo, startingLiquidity);
        sr.lpFeeAmt = feeTotals.lpFeeAmt;
        // Only depth the ledger held beyond the pool's real inventory may go unfilled; else the band cut it.
        if (shortfall) {
            require(
                s.physicalCap.shortCloseX64 >> 64 >= s.fundingState.inventoryX96.toUint256() >> 96,
                Errors.PriceImpactTooHigh()
            );
        }
        (sr.protocolFeeAmt, sr.creatorFeeAmt, sr.insuranceFeeAmt, sr.feeFundFeeAmt) =
            accrueSwapFees(s, sr.delta.amount1().abs(), feeTotals.creatorFeeNumerator, feeTotals.insuranceFeeNumerator);

        sr.totalFeeAmt = (sr.lpFeeAmt + sr.protocolFeeAmt + sr.creatorFeeAmt + sr.insuranceFeeAmt).toInt256();
    }

    /*//////////////////////////////////////////////////////////////////////////
                                 PHYSICAL CAPACITY
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Buys consume short-close depth and create long-close room; sells do the reverse. A terminal buy removes
    /// requested depth but credits only the filled amount to long-close room.
    function rotatePhysicalCapacity(PerpStorage storage s, int256 perpDelta, int256 filledPerpDelta) internal {
        PhysicalCapacity memory phys = s.physicalCap;
        uint256 filledX64 = filledPerpDelta.abs() << 64;
        if (perpDelta > 0) {
            uint256 requestedX64 = uint256(perpDelta) << 64;
            require(requestedX64 <= phys.shortCloseX64, Errors.ShortCloseCapacityExceeded());
            phys.shortCloseX64 -= requestedX64;
            phys.longCloseX64 += filledX64;
        } else {
            require(filledX64 <= phys.longCloseX64, Errors.LongCloseCapacityExceeded());
            phys.longCloseX64 -= filledX64;
            phys.shortCloseX64 += filledX64;
        }
        s.physicalCap = phys;
        emit IPerp.PhysicalCapacityUpdated(phys);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                     SWAP FEES
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Books USDC fees, socializing creator and protocol claims before insurance repays debt. Segment fee
    /// numerators are volume times E6 rates; feeFundFeeAmt is the finalized credit.
    function accrueSwapFees(
        PerpStorage storage s,
        uint256 volume,
        uint256 creatorFeeNumerator,
        uint256 insuranceFeeNumerator
    ) internal returns (uint256 protocolFeeAmt, uint256 creatorFeeAmt, uint256 insuranceFeeAmt, uint256 feeFundFeeAmt) {
        protocolFeeAmt = volume.fullMulDivUp(s.protocolFee, E6);
        creatorFeeAmt = creatorFeeNumerator.divUp(E6);
        insuranceFeeAmt = insuranceFeeNumerator.divUp(E6);
        FeeFund memory feeFund = s.feeFund;
        uint256 nonInsuranceFeeAmt = protocolFeeAmt + creatorFeeAmt;
        uint256 remainingNonInsuranceFees = _socializeLoss(s.solvencyState, nonInsuranceFeeAmt);
        if (nonInsuranceFeeAmt != 0) {
            uint256 protocolFees = remainingNonInsuranceFees.fullMulDiv(protocolFeeAmt, nonInsuranceFeeAmt);
            feeFund.protocolFees += protocolFees.toUint80();
            feeFund.creatorFees += (remainingNonInsuranceFees - protocolFees).toUint80();
        }
        uint256 remainingInsuranceFees = _creditInsurance(s.solvencyState, insuranceFeeAmt);
        feeFund.insurance += remainingInsuranceFees.toUint80();
        feeFundFeeAmt = remainingNonInsuranceFees + remainingInsuranceFees;
        s.feeFund = feeFund;
    }

    /*//////////////////////////////////////////////////////////////////////////
                                      SOLVENCY
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Repays bad debt from a USDC inflow and returns the remainder available for insurance.
    function creditInsurance(SolvencyState storage solvency, uint256 originalAmt)
        internal
        returns (uint256 remainingAmt)
    {
        return _creditInsurance(solvency, originalAmt);
    }

    /// @dev Haircuts a USDC claim against bad debt using active collateral, returning the payable remainder.
    function socializeLoss(SolvencyState storage solvency, uint256 originalAmt)
        internal
        returns (uint256 remainingAmt)
    {
        return _socializeLoss(solvency, originalAmt);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                     POOL STATE
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Reads the pool tick, square root price, and truncated AMM price.
    function poolState(PoolId poolId) internal view returns (int24 tick, uint160 sqrtAmmPriceX96, uint128 ammPriceX96) {
        return _poolState(poolId);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                 LIQUIDITY AMOUNTS
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Token0 capacity at X64 precision; shifting by 64 gives V4's floored whole-atom amount.
    function getAmount0X64(uint160 lower, uint160 upper, uint128 liquidity) internal pure returns (uint256) {
        uint256 numerator = (uint256(liquidity) << 96).fullMulDiv(upper - lower, upper);
        return numerator.fullMulDiv(1 << 64, lower);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                    TICK BITMAP
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Searches at or below tick when lte is true, otherwise above it; returns an initialized tick or the word
    /// boundary and reuses the memory bitmap cache.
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

    /*//////////////////////////////////////////////////////////////////////////
                                      PRIVATE
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Uses the segment's liquidity and fixed pre-swap prices. Replays V4's USD rounding so volumes sum to the
    /// fill; LP fees round up per segment, creator and insurance fees once per swap.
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

    /// @dev Reads and caches a pool tick-bitmap word.
    function _bitmapWord(PoolId poolId, int16 wordPos, BitmapCache memory bitmap) private view returns (uint256) {
        // Offset the unsigned word position so zero always denotes an empty cache, including for word zero.
        uint256 key = uint256(uint16(wordPos)) + 1;
        if (bitmap.key != key) {
            bitmap.key = key;
            bitmap.word = StateLibrary.getTickBitmap(POOL_MANAGER, poolId, wordPos);
        }
        return bitmap.word;
    }

    /// @dev Repays bad debt before making an inflow available to the insurance reserve.
    function _creditInsurance(SolvencyState storage solvency, uint256 originalAmt)
        private
        returns (uint256 remainingAmt)
    {
        if (originalAmt == 0) return 0;

        uint256 debt = solvency.badDebt;
        if (debt == 0) return originalAmt;

        uint256 debtPayment = originalAmt > debt ? debt : originalAmt;
        solvency.badDebt = (debt - debtPayment).toUint128();

        remainingAmt = originalAmt - debtPayment;
    }

    /// @dev Replays crossed ticks to update maker funding, inventory, and segment swap-fee growth.
    function _crossTicksAndAccrueSwapFees(
        PerpStorage storage s,
        PoolId poolId,
        Snapshot memory snap,
        int24 endingTick,
        uint160 endingSqrtPrice,
        bool zeroForOne,
        uint128 liquidity
    ) private returns (SwapFeeTotals memory feeTotals) {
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

    /// @dev Searches the next bitmap word using a fresh in-memory cache.
    function _nextInitializedTickWithinOneWord(PoolId poolId, int24 tick, bool lte)
        private
        view
        returns (int24 next, bool initialized)
    {
        BitmapCache memory bitmap;
        return nextInitializedTickWithinOneWord(poolId, tick, lte, bitmap);
    }

    /// @dev Reads the pool tick and converts its square root price to a truncated Q96 AMM price.
    function _poolState(PoolId poolId) private view returns (int24 tick, uint160 sqrtAmmPriceX96, uint128 ammPriceX96) {
        (sqrtAmmPriceX96, tick,,) = StateLibrary.getSlot0(POOL_MANAGER, poolId);
        ammPriceX96 = uint128(sqrtAmmPriceX96.fullMulDivN(sqrtAmmPriceX96, Q96_RES));
    }

    /// @dev Deducts the proportional bad-debt share from a payout, rounding the haircut up.
    function _socializeLoss(SolvencyState storage solvency, uint256 originalAmt)
        private
        returns (uint256 remainingAmt)
    {
        if (originalAmt == 0) return 0;

        uint256 debt = solvency.badDebt;
        uint256 margin = solvency.totalMargin;

        if (debt == 0) return originalAmt;

        // At zero margin the pro-rata haircut is total, so a claim within outstanding bad debt pays
        // nothing and retires that much debt. A larger claim is unfunded and still reverts.
        if (margin == 0) {
            require(originalAmt <= debt, Errors.NoSystemFunds());
            solvency.badDebt -= originalAmt.toUint128();
            emit IPerp.LossSocialized(originalAmt, originalAmt, solvency.badDebt);
            return 0;
        }

        uint256 claimBase = margin + debt;

        uint256 fee = originalAmt.fullMulDivUp(debt, claimBase);
        if (fee > debt) fee = debt;

        solvency.badDebt -= fee.toUint128();

        emit IPerp.LossSocialized(originalAmt, fee, solvency.badDebt);
        return originalAmt - fee;
    }

    /// @dev Stops once a buy can fill `remaining`; otherwise finds the in-band book's top (`sqrtPrice` if none).
    function _topOfBook(
        PoolId poolId,
        int24 tick,
        uint160 sqrtPrice,
        uint128 liquidity,
        uint160 sqrtCap,
        uint256 remaining
    ) private view returns (uint160 top) {
        top = sqrtPrice;
        while (true) {
            (int24 nextTick, bool initialized) = _nextInitializedTickWithinOneWord(poolId, tick, false);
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

    /// @dev Requires the module and cached protocol swap-fee rates to total at most 100%.
    function _validateSwapFeeRates(uint256 protocolFee, uint24 creatorFee, uint24 insuranceFee, uint24 lpFee)
        private
        pure
    {
        uint256 moduleFee = uint256(creatorFee) + insuranceFee + lpFee;
        require(moduleFee <= E6 && protocolFee <= E6 - moduleFee, Errors.AggregateSwapFeesTooHigh());
    }
}
