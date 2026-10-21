// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {PerpMock} from "../../mocks/PerpMock.sol";
import {SettableFunding} from "../../utils/PerpTestModules.sol";
import {LpFeeGrowthTestBase} from "../../utils/LpFeeGrowthTestBase.sol";

import {FixedPointMathLib} from "solady/src/utils/FixedPointMathLib.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import "src/libraries/Constants.sol";
import "src/libraries/Structs.sol";
import {FeeAmts} from "../../utils/Types.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";

contract LpFeeGrowthTest is LpFeeGrowthTestBase {
    using FixedPointMathLib for *;

    // Happy paths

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
        assertGt(perp.cumulatives().lpFeeGrowthGlobalX128, 0, "swap must accrue LP fees");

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

    function test_lpFees_CollectionConservesTwoMakerFees() public {
        openMaker1();
        openMaker2();
        Position memory maker1PosBefore = position(perp, posIds.maker1);
        Position memory maker2PosBefore = position(perp, posIds.maker2);
        openTaker1();

        Position memory taker1Pos = position(perp, posIds.taker1);
        (uint24 creatorFee, uint24 insuranceFee, uint24 lpFee) = fees.fees(0, PricePair(0, 0), PricePair(0, 0));
        FeeAmts memory taker1FeeAmts = feeAmts(taker1Pos, creatorFee, insuranceFee, lpFee);

        collectMakerFees(posIds.maker1, users.maker1);
        collectMakerFees(posIds.maker2, users.maker2);
        Position memory maker1PosAfter = position(perp, posIds.maker1);
        Position memory maker2PosAfter = position(perp, posIds.maker2);
        uint256 combinedMarginBeforeWithLpFee = maker1PosBefore.margin + maker2PosBefore.margin + taker1FeeAmts.lpFee;
        uint256 combinedMarginAfter = maker1PosAfter.margin + maker2PosAfter.margin;
        assertTrue(
            combinedMarginAfter == combinedMarginBeforeWithLpFee
                || combinedMarginAfter == combinedMarginBeforeWithLpFee - 1
        );
    }
}

contract LpFeeBoundaryTest is LpFeeGrowthTestBase {
    using FixedPointMathLib for *;

    int24 internal constant T = 39120; // 30-multiple boundary near the default index tick (39122)
    int24 internal constant LOWER = 38700; // maker A range: [LOWER, T]
    int24 internal constant UPPER = 39540; // maker B range: [T, UPPER]
    uint128 internal constant LIQ = 335000000;

    // ---- helpers ----

    function setUp() public override {
        super.setUp();
        updateBeacon(indexInsideTick(T));
        Modules memory m = modules;
        SettableFunding fixedFunding = new SettableFunding();
        fixedFunding.setRate(1e18);
        m.funding = fixedFunding;
        perp = createPerp(m);
        upgradeToPerpMock(perp);
        perp.touch();
        skip(1 hours);
        perp.touch();
        assertNotEq(perp.cumulatives().fundingX96, 0);
    }

    // Happy paths

    /// @dev With `snap.tick == T` (an initialized boundary) and a zero-for-one swap that descends
    /// through it, both adjacent makers must keep their share of the LP fee. Pre-fix the boundary was
    /// skipped and maker B (whose range starts at T) earned nothing.
    function test_zeroForOneCrossingBoundary_allocatesFeesToBothMakers() public {
        uint256 makerA = openMakerFor(users.maker1, 400e6, LOWER, T, LIQ);
        uint256 makerB = openMakerFor(users.maker2, 400e6, T, UPPER, LIQ);

        (int24 tickPre,,,) = perp.poolState();
        assertEq(tickPre, T, "snap.tick still on the initialized boundary after makers open");

        Position memory aBefore = perp.positions(makerA);
        Position memory bBefore = perp.positions(makerB);

        TickInfo memory beforeTick = PerpMock(address(perp)).tickInfo(T);
        Cumulatives memory globals = perp.cumulatives();
        (, uint160 sqrtBefore,,) = perp.poolState();
        uint256 crossVolume = SqrtPriceMath.getAmount1Delta(TickMath.getSqrtPriceAtTick(T), sqrtBefore, LIQ, false);
        (,, uint24 lpRate) = fees.fees(LIQ, PricePair(0, 0), PricePair(0, 0));
        uint256 atCrossGrowth =
            globals.lpFeeGrowthGlobalX128 + crossVolume.fullMulDivUp(lpRate, E6).fullMulDiv(Q128, LIQ);
        uint256 takerId = openTakerFor(users.taker1, TAKER_1_MARGIN, -0.3e6); // zero-for-one, descends through T

        (int24 tickPost,,,) = perp.poolState();
        assertLt(tickPost, T, "swap must descend through the boundary");

        TickInfo memory afterTick = PerpMock(address(perp)).tickInfo(T);
        assertEq(afterTick.cumlFundingOppX96, globals.fundingX96 - beforeTick.cumlFundingOppX96);
        assertEq(
            afterTick.cumlFundingDivSqrtPOppX192, globals.fundingDivSqrtPX192 - beforeTick.cumlFundingDivSqrtPOppX192
        );
        assertEq(afterTick.lpFeeGrowthOutsideX128, atCrossGrowth - beforeTick.lpFeeGrowthOutsideX128);
        uint256 lpFeeCharged = lpFeeChargedToTaker(perp.positions(takerId), 2);

        collectMakerFees(makerA, users.maker1);
        collectMakerFees(makerB, users.maker2);

        uint256 aFee = perp.positions(makerA).margin - aBefore.margin;
        uint256 bFee = perp.positions(makerB).margin - bBefore.margin;

        // Maker B supplied the liquidity for the slice swapped while price was inside tick T (above the
        // boundary). Skipping the boundary mis-credited that slice entirely to maker A, leaving B at 0.
        assertGt(bFee, 0, "at-boundary maker B must earn the pre-crossing slice");
        assertGt(aFee, 0, "below-boundary maker A earns the post-crossing slice");
        assertLe(aFee + bFee, lpFeeCharged, "maker fees cannot exceed the LP fee charged");
    }

    /// @dev Guards the break-condition half of the fix: when `snap.tick == T` is an initialized
    /// boundary but the swap stays above `sqrtP(T)`, the boundary must NOT be crossed (no over-cross),
    /// so the below-boundary maker is never credited and settlement does not revert.
    function test_zeroForOneStayingAboveBoundary_doesNotCross() public {
        uint256 makerA = openMakerFor(users.maker1, 400e6, LOWER, T, LIQ);
        uint256 makerB = openMakerFor(users.maker2, 400e6, T, UPPER, LIQ);

        Position memory aBefore = perp.positions(makerA);
        Position memory bBefore = perp.positions(makerB);

        openTakerFor(users.taker1, TAKER_1_MARGIN, -0.001e6); // small zero-for-one, stays inside tick T (boundary not crossed)

        (int24 tickPost,,,) = perp.poolState();
        assertEq(tickPost, T, "small swap stays within the starting tick (boundary not crossed)");

        collectMakerFees(makerA, users.maker1);
        collectMakerFees(makerB, users.maker2);

        uint256 aFee = perp.positions(makerA).margin - aBefore.margin;
        uint256 bFee = perp.positions(makerB).margin - bBefore.margin;

        assertEq(aFee, 0, "below-boundary maker A must not be credited when the boundary is not crossed");
        assertGt(bFee, 0, "active maker B earns the in-range fee");
    }
}
