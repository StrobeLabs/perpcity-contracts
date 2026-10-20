// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {LpFeeGrowthTestBase} from "../../utils/LpFeeGrowthTestBase.sol";
import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import {FixedPointMathLib} from "solady/src/utils/FixedPointMathLib.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import "src/libraries/Constants.sol";
import "src/libraries/Structs.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";

contract LpFeeGrowthTest is LpFeeGrowthTestBase {
    using SafeTransferLib for address;
    using FixedPointMathLib for *;

    function test_lpFeesAccrueToLiquidityUsedBeforeFinalTick() public {
        uint256 makerAPosId = openMakerFor(users.maker1, 400e6, MAKER_1_TICK_LOWER, BOUNDARY_TICK, MAKER_1_LIQUIDITY);
        uint256 makerBPosId = openMakerFor(users.maker2, 400e6, BOUNDARY_TICK, MAKER_2_TICK_UPPER, MAKER_1_LIQUIDITY);

        Position memory makerABefore = position(perp, makerAPosId);
        Position memory makerBBefore = position(perp, makerBPosId);

        uint256 takerPosId = openTakerFor(users.taker1, TAKER_1_MARGIN, 0.8e6);
        Position memory taker = position(perp, takerPosId);
        // Two replayed segments: the swap crosses BOUNDARY_TICK once and no bitmap-word boundary.
        uint256 lpFeeCharged = lpFeeChargedToTaker(taker, 2);

        collectMakerFees(makerAPosId, users.maker1);
        collectMakerFees(makerBPosId, users.maker2);

        uint256 makerAFee = position(perp, makerAPosId).margin - makerABefore.margin;
        uint256 makerBFee = position(perp, makerBPosId).margin - makerBBefore.margin;

        assertGt(makerAFee, 0);
        assertGt(makerBFee, 0);
        assertLt(makerBFee, lpFeeCharged);
        assertLe(makerAFee + makerBFee, lpFeeCharged);
    }

    /// @dev With a 100% LP fee the fee charged is the replayed quote-volume base itself, so it must equal the
    /// token1 the pool actually moved. V4 rounds a one-for-zero swap's token1 input up on every step; flooring
    /// the replayed segments instead undercharged the taker (and under-credited makers) by up to an atom per
    /// segment. The zero-for-one leg guards the polarity: token1 output is rounded down, as before.
    function test_lpFeeBaseMatchesPoolQuoteVolume() public {
        createFullLpFeeMarket();
        openMakerFor(users.maker1, 400e6, MAKER_1_TICK_LOWER, BOUNDARY_TICK, MAKER_1_LIQUIDITY);
        openMakerFor(users.maker2, 400e6, BOUNDARY_TICK, MAKER_2_TICK_UPPER, MAKER_1_LIQUIDITY);

        int24 tick = openTakerAssertingLpFeeBase(users.taker1, 0.8e6, "one-for-zero LP fee base");
        assertGt(tick, BOUNDARY_TICK, "long must cross the initialized boundary");

        tick = openTakerAssertingLpFeeBase(users.taker2, -0.8e6, "zero-for-one LP fee base");
        assertLt(tick, BOUNDARY_TICK, "short must cross back below the initialized boundary");
    }

    /// @dev A swap that stays inside one range replays as a single segment: one rounded delta per direction.
    function test_lpFeeBaseMatchesPoolQuoteVolume_singleRange() public {
        createFullLpFeeMarket();
        openMakerFor(users.maker1, 400e6, MAKER_1_TICK_LOWER, BOUNDARY_TICK, MAKER_1_LIQUIDITY);
        openMakerFor(users.maker2, 400e6, BOUNDARY_TICK, MAKER_2_TICK_UPPER, MAKER_1_LIQUIDITY);

        int24 tick = openTakerAssertingLpFeeBase(users.taker1, 0.2e6, "one-for-zero, single range");
        assertLt(tick, BOUNDARY_TICK, "long must stay inside the first range");

        tick = openTakerAssertingLpFeeBase(users.taker2, -0.2e6, "zero-for-one, single range");
        assertGt(tick, MAKER_1_TICK_LOWER, "short must stay inside the first range");
    }

    /// @dev V4 also splits a swap at every tick-bitmap word boundary, initialized or not, and rounds each piece on
    /// its own; the replay must split there too, or a buy crossing a word comes up an atom short. The market is
    /// created just above the word boundary so a small short crosses it and a small long crosses back.
    function test_lpFeeBaseMatchesPoolQuoteVolume_crossesWordBoundary() public {
        uint256 sqrtPrice = TickMath.getSqrtPriceAtTick(WORD_BOUNDARY_TICK + 75);
        updateBeacon(sqrtPrice.fullMulDiv(sqrtPrice, Q96));
        createFullLpFeeMarket();
        openMakerFor(users.maker1, 400e6, WORD_BOUNDARY_TICK - 300, WORD_BOUNDARY_TICK + 300, MAKER_1_LIQUIDITY);
        (int24 tick,,,) = perp.poolState();
        assertGt(tick, WORD_BOUNDARY_TICK, "market must start above the word boundary");

        tick = openTakerAssertingLpFeeBase(users.taker1, -0.3e6, "zero-for-one across a word");
        assertLt(tick, WORD_BOUNDARY_TICK, "short must cross the word boundary");
        assertGt(tick, WORD_BOUNDARY_TICK - 300, "short must stay inside the maker range");

        tick = openTakerAssertingLpFeeBase(users.taker2, 0.3e6, "one-for-zero across a word");
        assertGt(tick, WORD_BOUNDARY_TICK, "long must cross back over the word boundary");
    }

    /// @dev A tick's outside value depends on when it was initialized, so fee growth inside a range can underflow
    /// without the global counter ever wrapping. Here the shared upper tick is initialized before any fees and the new
    /// lower tick after, both below the price, so the new range's inside value is negative mod 2^256.
    function test_lpFeeGrowthInsideUnderflowsBelowPrice() public {
        openMakerFor(users.maker1, 400e6, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, MAKER_1_LIQUIDITY);
        openMakerFor(users.maker2, 400e6, 36600, 37500, MAKER_2_LIQUIDITY);

        openTakerFor(users.taker1, TAKER_1_MARGIN, 0.2e6);
        assertGt(cumulatives(perp).lpFeeGrowthGlobalX128, 0, "swap must accrue LP fees");

        uint256 posId = openMakerFor(users.maker2, 400e6, 37200, 37500, MAKER_2_LIQUIDITY);
        uint256 marginBefore = position(perp, posId).margin;
        collectMakerFees(posId, users.maker2);
        assertEq(position(perp, posId).margin, marginBefore, "out-of-range maker must earn no LP fees");
    }

    function test_lpFeeReplay_ExactLandingOnSharedTickThenReverse() public {
        setUpReplayMarket();

        (int24 tick, uint160 sqrtPrice,, uint128 liquidity) = perp.poolState();
        assertLt(tick, REPLAY_SHARED_TICK);
        uint160 sharedSqrtPrice = TickMath.getSqrtPriceAtTick(REPLAY_SHARED_TICK);
        replaySwap(int256(SqrtPriceMath.getAmount0Delta(sqrtPrice, sharedSqrtPrice, liquidity, false)));
        (tick, sqrtPrice,,) = perp.poolState();
        assertEq(tick, REPLAY_SHARED_TICK, "one-for-zero lands on the tick");
        assertEq(sqrtPrice, sharedSqrtPrice, "one-for-zero lands on the tick price");
        assertReplayInventory();

        replaySwap(-0.1e6);
        assertReplayInventory();
        replaySwap(0.3e6);
        assertReplayInventory();

        (, sqrtPrice,, liquidity) = perp.poolState();
        replaySwap(-int256(SqrtPriceMath.getAmount0Delta(sharedSqrtPrice, sqrtPrice, liquidity, true)));
        (tick, sqrtPrice,,) = perp.poolState();
        assertEq(tick, REPLAY_SHARED_TICK - 1, "zero-for-one landing sets tick - 1");
        assertEq(sqrtPrice, sharedSqrtPrice, "zero-for-one lands on the tick price");
        assertReplayInventory();

        replaySwap(0.05e6);
        assertReplayInventory();
        replaySwap(-0.2e6);
        assertReplayInventory();

        assertReplayFeesConserved();
    }
}
