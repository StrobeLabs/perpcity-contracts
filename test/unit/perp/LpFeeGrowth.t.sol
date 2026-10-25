// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { SqrtPriceMath } from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady/src/utils/SafeCastLib.sol";
import { E6, Q128, Q96 } from "src/libraries/Constants.sol";
import {
    AdjustTakerParams,
    Cumulatives,
    Maker,
    Modules,
    Position,
    PositionPreview,
    PricePair,
    TickInfo
} from "src/libraries/Structs.sol";

import { PerpMock } from "../../mocks/PerpMock.sol";
import { LpFeeGrowthTestBase } from "../../utils/LpFeeGrowthTestBase.sol";
import { SettableFunding } from "../../mocks/Funding.sol";
import { FlatFees } from "../../mocks/Fees.sol";
import { WidePriceImpact } from "../../mocks/PriceImpact.sol";

contract LpFeeGrowthTest is LpFeeGrowthTestBase {
    using FixedPointMathLib for *;
    using SafeCastLib for uint256;

    struct FeeAmts {
        uint256 creatorFee;
        uint256 insuranceFee;
        uint256 lpFee;
        uint256 protocolFee;
        uint128 totalFee;
    }

    uint128 internal constant FULL_FEE_TAKER_MARGIN = 100e6;

    // Happy paths

    function test_openTaker_LpFeesAccrueToLiquidityUsedBeforeFinalTick() public {
        uint256 makerAPosId =
            openMaker(makerParams(users.maker1, MAKER_MARGIN, MAKER_1_TICK_LOWER, BOUNDARY_TICK, MAKER_1_LIQUIDITY));
        uint256 makerBPosId =
            openMaker(makerParams(users.maker2, MAKER_MARGIN, BOUNDARY_TICK, MAKER_2_TICK_UPPER, MAKER_1_LIQUIDITY));

        Position memory makerABefore = perp.positions(makerAPosId);
        Position memory makerBBefore = perp.positions(makerBPosId);

        uint256 takerPosId = openTakerFor(users.taker1, TAKER_1_MARGIN, 0.8e6);
        Position memory taker = perp.positions(takerPosId);
        // Two replayed segments: the swap crosses BOUNDARY_TICK once and no bitmap-word boundary.
        uint256 lpFeeCharged = lpFeeChargedToTaker(taker, TAKER_1_MARGIN, 2);

        collectMakerFees(makerAPosId, users.maker1);
        collectMakerFees(makerBPosId, users.maker2);

        uint256 makerAFee = perp.positions(makerAPosId).margin - makerABefore.margin;
        uint256 makerBFee = perp.positions(makerBPosId).margin - makerBBefore.margin;

        assertGt(makerAFee, 0);
        assertGt(makerBFee, 0);
        assertLt(makerBFee, lpFeeCharged);
        assertLe(makerAFee + makerBFee, lpFeeCharged);
    }

    /// @dev With a 100% LP fee the fee charged is the replayed quote-volume base itself, so it must equal the
    /// token1 the pool actually moved. V4 rounds a one-for-zero swap's token1 input up on every step; flooring
    /// the replayed segments instead undercharged the taker (and under-credited makers) by up to an atom per
    /// segment. The zero-for-one leg guards the polarity: token1 output is rounded down, as before.
    function test_openTaker_LpFeeBaseMatchesPoolQuoteVolume() public {
        createFullLpFeePerp();
        openMaker(makerParams(users.maker1, MAKER_MARGIN, MAKER_1_TICK_LOWER, BOUNDARY_TICK, MAKER_1_LIQUIDITY));
        openMaker(makerParams(users.maker2, MAKER_MARGIN, BOUNDARY_TICK, MAKER_2_TICK_UPPER, MAKER_1_LIQUIDITY));

        int24 tick = _openTakerAssertingLpFeeBase(users.taker1, 0.8e6, "one-for-zero LP fee base");
        assertGt(tick, BOUNDARY_TICK, "long must cross the initialized boundary");

        tick = _openTakerAssertingLpFeeBase(users.taker2, -0.8e6, "zero-for-one LP fee base");
        assertLt(tick, BOUNDARY_TICK, "short must cross back below the initialized boundary");
    }

    /// @dev A swap that stays inside one range replays as a single segment: one rounded delta per direction.
    function test_openTaker_LpFeeBaseMatchesPoolQuoteVolume_SingleRange() public {
        createFullLpFeePerp();
        openMaker(makerParams(users.maker1, MAKER_MARGIN, MAKER_1_TICK_LOWER, BOUNDARY_TICK, MAKER_1_LIQUIDITY));
        openMaker(makerParams(users.maker2, MAKER_MARGIN, BOUNDARY_TICK, MAKER_2_TICK_UPPER, MAKER_1_LIQUIDITY));

        int24 tick = _openTakerAssertingLpFeeBase(users.taker1, 0.2e6, "one-for-zero, single range");
        assertLt(tick, BOUNDARY_TICK, "long must stay inside the first range");

        tick = _openTakerAssertingLpFeeBase(users.taker2, -0.2e6, "zero-for-one, single range");
        assertGt(tick, MAKER_1_TICK_LOWER, "short must stay inside the first range");
    }

    /// @dev V4 also splits a swap at every tick-bitmap word boundary, initialized or not, and rounds each piece on
    /// its own; the replay must split there too, or a buy crossing a word comes up an atom short. The market is
    /// created just above the word boundary so a small short crosses it and a small long crosses back.
    function test_openTaker_LpFeeBaseMatchesPoolQuoteVolume_CrossesWordBoundary() public {
        uint256 sqrtPrice = TickMath.getSqrtPriceAtTick(WORD_BOUNDARY_TICK + 75);
        updateBeacon(sqrtPrice.fullMulDiv(sqrtPrice, Q96));
        createFullLpFeePerp();
        openMaker(
            makerParams(
                users.maker1, MAKER_MARGIN, WORD_BOUNDARY_TICK - 300, WORD_BOUNDARY_TICK + 300, MAKER_1_LIQUIDITY
            )
        );
        (int24 tick,,,) = perp.poolState();
        assertGt(tick, WORD_BOUNDARY_TICK, "market must start above the word boundary");

        tick = _openTakerAssertingLpFeeBase(users.taker2, -0.3e6, "zero-for-one across a word");
        assertLt(tick, WORD_BOUNDARY_TICK, "short must cross the word boundary");
        assertGt(tick, WORD_BOUNDARY_TICK - 300, "short must stay inside the maker range");

        tick = _openTakerAssertingLpFeeBase(users.taker1, 0.3e6, "one-for-zero across a word");
        assertGt(tick, WORD_BOUNDARY_TICK, "long must cross back over the word boundary");
    }

    /// @dev A tick's outside value depends on when it was initialized, so fee growth inside a range can underflow
    /// without the global counter ever wrapping. Here the shared upper tick is initialized before any fees and the new
    /// lower tick after, both below the price, so the new range's inside value is negative mod 2^256.
    function test_adjustMaker_LpFeeGrowthInsideUnderflowsBelowPrice() public {
        openMaker(makerParams(users.maker1, MAKER_MARGIN, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, MAKER_1_LIQUIDITY));
        openMaker(makerParams(users.maker2, MAKER_MARGIN, 36_600, 37_500, MAKER_2_LIQUIDITY));

        openTakerFor(users.taker1, TAKER_1_MARGIN, 0.2e6);
        assertGt(perp.cumulatives().lpFeeGrowthGlobalX128, 0, "swap must accrue LP fees");

        uint256 posId = openMaker(makerParams(users.maker2, MAKER_MARGIN, 37_200, 37_500, MAKER_2_LIQUIDITY));
        uint256 marginBefore = perp.positions(posId).margin;
        collectMakerFees(posId, users.maker2);
        assertEq(perp.positions(posId).margin, marginBefore, "out-of-range maker must earn no LP fees");
    }

    function test_openTaker_LpFeeReplay_ExactLandingOnSharedTickThenReverse() public {
        setUpReplayPerp();

        (int24 tick, uint160 sqrtPrice,, uint128 liquidity) = perp.poolState();
        assertLt(tick, BOUNDARY_TICK);
        uint160 sharedSqrtPrice = TickMath.getSqrtPriceAtTick(BOUNDARY_TICK);
        replaySwap(int256(SqrtPriceMath.getAmount0Delta(sqrtPrice, sharedSqrtPrice, liquidity, false)));
        (tick, sqrtPrice,,) = perp.poolState();
        assertEq(tick, BOUNDARY_TICK, "one-for-zero lands on the tick");
        assertEq(sqrtPrice, sharedSqrtPrice, "one-for-zero lands on the tick price");
        assertReplayInventory();

        replaySwap(-0.1e6);
        assertReplayInventory();
        replaySwap(0.3e6);
        assertReplayInventory();

        (, sqrtPrice,, liquidity) = perp.poolState();
        replaySwap(-int256(SqrtPriceMath.getAmount0Delta(sharedSqrtPrice, sqrtPrice, liquidity, true)));
        (tick, sqrtPrice,,) = perp.poolState();
        assertEq(tick, BOUNDARY_TICK - 1, "zero-for-one landing sets tick - 1");
        assertEq(sqrtPrice, sharedSqrtPrice, "zero-for-one lands on the tick price");
        assertReplayInventory();

        replaySwap(0.05e6);
        assertReplayInventory();
        replaySwap(-0.2e6);
        assertReplayInventory();

        assertReplayFeesConserved();
    }

    function test_adjustMaker_LpFeeCollectionConservesTwoMakerFees() public {
        openMaker1();
        openMaker2();
        Position memory maker1PosBefore = perp.positions(posIds.maker1);
        Position memory maker2PosBefore = perp.positions(posIds.maker2);
        openTaker1();

        Position memory taker1Pos = perp.positions(posIds.taker1);
        (uint24 creatorFee, uint24 insuranceFee, uint24 lpFee) = fees.fees(0, PricePair(0, 0), PricePair(0, 0));
        FeeAmts memory taker1FeeAmts = _feeAmts(taker1Pos, creatorFee, insuranceFee, lpFee);

        collectMakerFees(posIds.maker1, users.maker1);
        collectMakerFees(posIds.maker2, users.maker2);
        Position memory maker1PosAfter = perp.positions(posIds.maker1);
        Position memory maker2PosAfter = perp.positions(posIds.maker2);
        uint256 combinedMarginBeforeWithLpFee = maker1PosBefore.margin + maker2PosBefore.margin + taker1FeeAmts.lpFee;
        uint256 combinedMarginAfter = maker1PosAfter.margin + maker2PosAfter.margin;
        assertTrue(
            combinedMarginAfter == combinedMarginBeforeWithLpFee
                || combinedMarginAfter == combinedMarginBeforeWithLpFee - 1
        );
    }

    // Helpers

    /// @dev Opens a taker on the 100% LP-fee market and asserts the fee taken from its margin equals the token1 the
    /// pool moved, i.e. the replayed segment bases sum to |amount1|. Returns the post-swap pool tick.
    function _openTakerAssertingLpFeeBase(
        address holder,
        int256 perpDelta,
        string memory label
    )
        internal
        returns (int24 tick)
    {
        Position memory taker = perp.positions(openTakerFor(holder, FULL_FEE_TAKER_MARGIN, perpDelta));
        assertEq(FULL_FEE_TAKER_MARGIN - taker.margin, taker.delta.amount1().abs(), label);
        (tick,,,) = perp.poolState();
    }

    function _feeAmts(
        Position memory pos,
        uint24 creatorFee,
        uint24 insuranceFee,
        uint24 lpFee
    )
        internal
        pure
        returns (FeeAmts memory)
    {
        uint256 volume = pos.delta.amount1().abs();

        uint256 creatorFeeAmt = volume.fullMulDivUp(creatorFee, E6);
        uint256 insuranceFeeAmt = volume.fullMulDivUp(insuranceFee, E6);
        uint256 lpFeeAmt = volume.fullMulDivUp(lpFee, E6);
        uint256 protocolFeeAmt = volume.fullMulDivUp(PROTOCOL_FEE, E6);
        uint128 totalFeeAmt = (creatorFeeAmt + insuranceFeeAmt + lpFeeAmt + protocolFeeAmt).toUint128();

        return FeeAmts({
            creatorFee: creatorFeeAmt,
            insuranceFee: insuranceFeeAmt,
            lpFee: lpFeeAmt,
            protocolFee: protocolFeeAmt,
            totalFee: totalFeeAmt
        });
    }
}

contract LpFeeBoundaryTest is LpFeeGrowthTestBase {
    using FixedPointMathLib for *;

    /// @dev The initialized boundary the market starts on: the tick-spacing multiple at the default index tick (39122).
    /// Maker A holds [MAKER_1_TICK_LOWER, START_TICK] and maker B [START_TICK, MAKER_1_TICK_UPPER].
    int24 internal constant START_TICK = 39_120;

    function setUp() public override {
        super.setUp();
        updateBeacon(indexInsideTick(START_TICK));
        Modules memory m = modules;
        SettableFunding fixedFunding = new SettableFunding();
        vm.label(address(fixedFunding), "SettableFunding");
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

    /// @dev With `snap.tick == START_TICK` (an initialized boundary) and a zero-for-one swap that descends
    /// through it, both adjacent makers must keep their share of the LP fee. Pre-fix the boundary was
    /// skipped and maker B (whose range starts at START_TICK) earned nothing.
    function test_openTaker_ZeroForOneCrossingBoundary_AllocatesFeesToBothMakers() public {
        uint256 makerA =
            openMaker(makerParams(users.maker1, MAKER_MARGIN, MAKER_1_TICK_LOWER, START_TICK, MAKER_1_LIQUIDITY));
        uint256 makerB =
            openMaker(makerParams(users.maker2, MAKER_MARGIN, START_TICK, MAKER_1_TICK_UPPER, MAKER_1_LIQUIDITY));

        (int24 tickPre,,,) = perp.poolState();
        assertEq(tickPre, START_TICK, "snap.tick still on the initialized boundary after makers open");

        Position memory aBefore = perp.positions(makerA);
        Position memory bBefore = perp.positions(makerB);

        TickInfo memory beforeTick = PerpMock(address(perp)).tickInfo(START_TICK);
        Cumulatives memory globals = perp.cumulatives();
        (, uint160 sqrtBefore,,) = perp.poolState();
        uint256 crossVolume = SqrtPriceMath.getAmount1Delta(
            TickMath.getSqrtPriceAtTick(START_TICK), sqrtBefore, MAKER_1_LIQUIDITY, false
        );
        (,, uint24 lpRate) = fees.fees(MAKER_1_LIQUIDITY, PricePair(0, 0), PricePair(0, 0));
        uint256 atCrossGrowth =
            globals.lpFeeGrowthGlobalX128 + crossVolume.fullMulDivUp(lpRate, E6).fullMulDiv(Q128, MAKER_1_LIQUIDITY);
        uint256 takerId = openTakerFor(users.taker2, TAKER_2_MARGIN, -0.3e6); // zero-for-one, descends through
        // START_TICK

        (int24 tickPost,,,) = perp.poolState();
        assertLt(tickPost, START_TICK, "swap must descend through the boundary");

        TickInfo memory afterTick = PerpMock(address(perp)).tickInfo(START_TICK);
        assertEq(afterTick.cumlFundingOppX96, globals.fundingX96 - beforeTick.cumlFundingOppX96);
        assertEq(
            afterTick.cumlFundingDivSqrtPOppX192, globals.fundingDivSqrtPX192 - beforeTick.cumlFundingDivSqrtPOppX192
        );
        assertEq(afterTick.lpFeeGrowthOutsideX128, atCrossGrowth - beforeTick.lpFeeGrowthOutsideX128);
        uint256 lpFeeCharged = lpFeeChargedToTaker(perp.positions(takerId), TAKER_2_MARGIN, 2);

        collectMakerFees(makerA, users.maker1);
        collectMakerFees(makerB, users.maker2);

        uint256 aFee = perp.positions(makerA).margin - aBefore.margin;
        uint256 bFee = perp.positions(makerB).margin - bBefore.margin;

        // Maker B supplied the liquidity for the slice swapped while price was inside tick START_TICK (above the
        // boundary). Skipping the boundary mis-credited that slice entirely to maker A, leaving B at 0.
        assertGt(bFee, 0, "at-boundary maker B must earn the pre-crossing slice");
        assertGt(aFee, 0, "below-boundary maker A earns the post-crossing slice");
        assertLe(aFee + bFee, lpFeeCharged, "maker fees cannot exceed the LP fee charged");
    }

    /// @dev Guards the break-condition half of the fix: when `snap.tick == START_TICK` is an initialized
    /// boundary but the swap stays above `sqrtP(START_TICK)`, the boundary must NOT be crossed (no over-cross),
    /// so the below-boundary maker is never credited and settlement does not revert.
    function test_openTaker_ZeroForOneStayingAboveBoundary_DoesNotCross() public {
        uint256 makerA =
            openMaker(makerParams(users.maker1, MAKER_MARGIN, MAKER_1_TICK_LOWER, START_TICK, MAKER_1_LIQUIDITY));
        uint256 makerB =
            openMaker(makerParams(users.maker2, MAKER_MARGIN, START_TICK, MAKER_1_TICK_UPPER, MAKER_1_LIQUIDITY));

        Position memory aBefore = perp.positions(makerA);
        Position memory bBefore = perp.positions(makerB);

        // small zero-for-one, stays inside tick START_TICK (boundary not crossed)
        openTakerFor(users.taker2, TAKER_2_MARGIN, -0.001e6);

        (int24 tickPost,,,) = perp.poolState();
        assertEq(tickPost, START_TICK, "small swap stays within the starting tick (boundary not crossed)");

        collectMakerFees(makerA, users.maker1);
        collectMakerFees(makerB, users.maker2);

        uint256 aFee = perp.positions(makerA).margin - aBefore.margin;
        uint256 bFee = perp.positions(makerB).margin - bBefore.margin;

        assertEq(aFee, 0, "below-boundary maker A must not be credited when the boundary is not crossed");
        assertGt(bFee, 0, "active maker B earns the in-range fee");
    }
}

contract LpFeeRolloverTest is LpFeeGrowthTestBase {
    function test_lpFeeGrowth_RolloverPreservesSwapAndUtilizationEntitlementAcrossBothEndpoints() public {
        modules.priceImpact = new WidePriceImpact();
        vm.label(address(modules.priceImpact), "WidePriceImpact");
        setUpReplayPerp();
        FlatFees utilizationFees = new FlatFees(0, 0, uint24(E6), 1e18, 2e18, 0);
        vm.label(address(utilizationFees), "RolloverFees");
        vm.prank(address(governor));
        perp.setFeesModule(utilizationFees);
        LpFeeRolloverPerp implementation = new LpFeeRolloverPerp();
        vm.label(address(implementation), "LpFeeRolloverPerp");
        vm.prank(users.perpOwner);
        perp.upgradeToAndCall(address(implementation), "");

        uint256 initial = vm.snapshotState();
        (uint256[3] memory expected, int256[3] memory expectedFunding, uint256 beforePending) = _rolloverPath();
        // First cross the global modulus during the swap path; then place the lazy-preview interval at rollover.
        uint256[2] memory offsets = [type(uint256).max - 1, type(uint256).max - beforePending - 1];
        for (uint256 scenario; scenario < offsets.length; ++scenario) {
            assertTrue(vm.revertToState(initial));
            (int24 currentTick,,,) = perp.poolState();
            LpFeeRolloverPerp(address(perp)).shiftLpHistory(offsets[scenario], replayMakers, currentTick);
            for (uint256 i; i < replayMakers.length; ++i) {
                assertEq(perp.previewPosition(replayMakers[i]).pendingLpFees, 0, "history is already checkpointed");
            }
            (uint256[3] memory actual, int256[3] memory actualFunding, uint256 pendingGlobal) = _rolloverPath();
            assertEq(abi.encode(actual), abi.encode(expected), "rollover preserves each maker's exact entitlement");
            assertEq(abi.encode(actualFunding), abi.encode(expectedFunding), "funding attribution is unchanged");
            assertLt(perp.cumulatives().lpFeeGrowthGlobalX128, offsets[scenario], "real accrual crosses the modulus");
            if (scenario == 1) assertEq(pendingGlobal, type(uint256).max - 1, "preview starts at rollover");
        }
    }

    function _rolloverPath()
        internal
        returns (uint256[3] memory rewards, int256[3] memory funding, uint256 beforePending)
    {
        uint256 longId = openTakerFor(users.taker1, REPLAY_TAKER_MARGIN, 0.8e6);
        (int24 tick,,,) = perp.poolState();
        assertGt(tick, BOUNDARY_TICK, "cross the upper endpoint");
        skip(1 hours);
        perp.touch();
        assertGt(perp.cumulatives().longUtilPaymentsX96, 0, "utilization precedes the reverse crossing");
        // Retire the long's closing-capacity claim before descending past the range that supplied it.
        AdjustTakerParams memory close = adjustTakerParams(longId, 0, -0.8e6, true);
        close.maxTotalFee = type(uint256).max;
        vm.prank(users.taker1);
        perp.adjustTaker(close);
        assertEq(perp.positionOwner(longId), address(0), "reverse leg first retires the original long");
        replaySwap(-1.4e6);
        (tick,,,) = perp.poolState();
        assertLt(tick, MAKER_1_TICK_LOWER, "cross the lower endpoint");
        beforePending = perp.cumulatives().lpFeeGrowthGlobalX128;
        uint256 alreadyAccrued = perp.previewPosition(replayMakers[0]).pendingLpFees;
        skip(2 hours);
        PositionPreview[3] memory previews;
        for (uint256 i; i < replayMakers.length; ++i) {
            previews[i] = perp.previewPosition(replayMakers[i]);
        }
        assertGt(previews[0].pendingLpFees, alreadyAccrued, "preview composes pending utilization growth");
        perp.touch();

        address[3] memory holders = [users.maker1, users.maker1, users.maker2];
        for (uint256 i; i < replayMakers.length; ++i) {
            Maker memory maker = perp.makerDetails(replayMakers[i]);
            (, uint256 inside) =
                LpFeeRolloverPerp(address(perp)).makerCheckpoints(maker.tickLower, maker.tickUpper, tick);
            uint256 growth;
            unchecked {
                growth = inside - maker.lastLpFeeGrowthInsideX128;
            }
            assertLt(growth, uint256(1) << 160, "this workload's true growth is below one modulus");
            // True growth is far below a modulus. Split at Q128 to avoid multiplying a near-modulus value.
            rewards[i] = (growth / Q128) * maker.liquidity + ((growth % Q128) * maker.liquidity) / Q128;
            funding[i] = previews[i].pendingFunding;
            assertGt(rewards[i], 0, "each maker receives its attributed segments");
            assertEq(previews[i].pendingLpFees, rewards[i], "preview matches independent sub-modulus entitlement");
            uint256 margin = perp.positions(replayMakers[i]).margin;
            collectMakerFees(replayMakers[i], holders[i]);
            assertEq(
                int256(uint256(perp.positions(replayMakers[i]).margin)),
                int256(margin + rewards[i]) - funding[i],
                "settlement pays the same entitlement exactly once"
            );
            assertEq(perp.previewPosition(replayMakers[i]).pendingLpFees, 0, "settled LP checkpoint is fresh");
        }
    }
}

/// @dev Seeds only settled historical growth. All subsequent accrual, crossings, preview and settlement are real.
contract LpFeeRolloverPerp is PerpMock {
    function shiftLpHistory(uint256 offset, uint256[3] calldata makerIds, int24 currentTick) external {
        unchecked {
            _s.cumls.lpFeeGrowthGlobalX128 += offset;
            for (uint256 i; i < makerIds.length; ++i) {
                Maker storage maker = _s.makers[makerIds[i]];
                if (currentTick >= maker.tickLower && currentTick < maker.tickUpper) {
                    maker.lastLpFeeGrowthInsideX128 += offset;
                }
            }
        }
    }
}
