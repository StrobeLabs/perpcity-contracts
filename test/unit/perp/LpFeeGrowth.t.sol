// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "src/Perp.sol";
import {FlatFees} from "../../utils/PerpTestModules.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import "src/libraries/Constants.sol";
import "src/libraries/Structs.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {PerpFundingLogic} from "src/libraries/PerpFundingLogic.sol";

contract LpFeeGrowthTest is Base {
    using SafeTransferLib for address;
    using FixedPointMathLib for *;
    using SafeCastLib for *;

    /// @dev Initialized maker boundary a few tick spacings above the default index tick (39122).
    int24 internal constant BOUNDARY_TICK = 39300;
    /// @dev A tick-bitmap word spans 256 * TICK_SPACING = 7680 ticks. 38400 is the word boundary just below the
    /// default index tick; no maker in these tests initializes it.
    int24 internal constant WORD_BOUNDARY_TICK = 38400;
    uint128 internal constant FULL_FEE_TAKER_MARGIN = 100e6;

    Perp public perp;

    function setUp() public override {
        super.setUp();
        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
            )
        );
    }

    function test_lpFeesAccrueToLiquidityUsedBeforeFinalTick() public {
        uint256 makerAPosId =
            openMaker(MAKER_1_OPENER, MAKER_1_HOLDER, 400e6, MAKER_1_TICK_LOWER, BOUNDARY_TICK, MAKER_1_LIQUIDITY);
        uint256 makerBPosId =
            openMaker(MAKER_2_OPENER, MAKER_2_HOLDER, 400e6, BOUNDARY_TICK, MAKER_2_TICK_UPPER, MAKER_1_LIQUIDITY);

        Position memory makerABefore = position(perp, makerAPosId);
        Position memory makerBBefore = position(perp, makerBPosId);

        uint256 takerPosId = openTaker(TAKER_1_OPENER, TAKER_1_HOLDER, TAKER_1_MARGIN, 0.8e6);
        Position memory taker = position(perp, takerPosId);
        // Two replayed segments: the swap crosses BOUNDARY_TICK once and no bitmap-word boundary.
        uint256 lpFeeCharged = lpFeeChargedToTaker(taker, 2);

        collectMakerFees(makerAPosId, MAKER_1_HOLDER);
        collectMakerFees(makerBPosId, MAKER_2_HOLDER);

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
        createFullLpFeeMarket("fullLpFee");
        openMaker(MAKER_1_OPENER, MAKER_1_HOLDER, 400e6, MAKER_1_TICK_LOWER, BOUNDARY_TICK, MAKER_1_LIQUIDITY);
        openMaker(MAKER_2_OPENER, MAKER_2_HOLDER, 400e6, BOUNDARY_TICK, MAKER_2_TICK_UPPER, MAKER_1_LIQUIDITY);

        int24 tick = openTakerAssertingLpFeeBase(TAKER_1_OPENER, TAKER_1_HOLDER, 0.8e6, "one-for-zero LP fee base");
        assertGt(tick, BOUNDARY_TICK, "long must cross the initialized boundary");

        tick = openTakerAssertingLpFeeBase(TAKER_2_OPENER, TAKER_2_HOLDER, -0.8e6, "zero-for-one LP fee base");
        assertLt(tick, BOUNDARY_TICK, "short must cross back below the initialized boundary");
    }

    /// @dev A swap that stays inside one range replays as a single segment: one rounded delta per direction.
    function test_lpFeeBaseMatchesPoolQuoteVolume_singleRange() public {
        createFullLpFeeMarket("fullLpFeeSingleRange");
        openMaker(MAKER_1_OPENER, MAKER_1_HOLDER, 400e6, MAKER_1_TICK_LOWER, BOUNDARY_TICK, MAKER_1_LIQUIDITY);
        openMaker(MAKER_2_OPENER, MAKER_2_HOLDER, 400e6, BOUNDARY_TICK, MAKER_2_TICK_UPPER, MAKER_1_LIQUIDITY);

        int24 tick = openTakerAssertingLpFeeBase(TAKER_1_OPENER, TAKER_1_HOLDER, 0.2e6, "one-for-zero, single range");
        assertLt(tick, BOUNDARY_TICK, "long must stay inside the first range");

        tick = openTakerAssertingLpFeeBase(TAKER_2_OPENER, TAKER_2_HOLDER, -0.2e6, "zero-for-one, single range");
        assertGt(tick, MAKER_1_TICK_LOWER, "short must stay inside the first range");
    }

    /// @dev V4 also splits a swap at every tick-bitmap word boundary, initialized or not, and rounds each piece on
    /// its own; the replay must split there too, or a buy crossing a word comes up an atom short. The market is
    /// created just above the word boundary so a small short crosses it and a small long crosses back.
    function test_lpFeeBaseMatchesPoolQuoteVolume_crossesWordBoundary() public {
        uint256 sqrtPrice = TickMath.getSqrtPriceAtTick(WORD_BOUNDARY_TICK + 75);
        updateBeacon(sqrtPrice.fullMulDiv(sqrtPrice, Q96));
        createFullLpFeeMarket("fullLpFeeWordBoundary");
        openMaker(
            MAKER_1_OPENER, MAKER_1_HOLDER, 400e6, WORD_BOUNDARY_TICK - 300, WORD_BOUNDARY_TICK + 300, MAKER_1_LIQUIDITY
        );
        (int24 tick,,,) = perp.poolState();
        assertGt(tick, WORD_BOUNDARY_TICK, "market must start above the word boundary");

        tick = openTakerAssertingLpFeeBase(TAKER_1_OPENER, TAKER_1_HOLDER, -0.3e6, "zero-for-one across a word");
        assertLt(tick, WORD_BOUNDARY_TICK, "short must cross the word boundary");
        assertGt(tick, WORD_BOUNDARY_TICK - 300, "short must stay inside the maker range");

        tick = openTakerAssertingLpFeeBase(TAKER_2_OPENER, TAKER_2_HOLDER, 0.3e6, "one-for-zero across a word");
        assertGt(tick, WORD_BOUNDARY_TICK, "long must cross back over the word boundary");
    }

    /// @dev A tick's outside value depends on when it was initialized, so fee growth inside a range can underflow
    /// without the global counter ever wrapping. Here the shared upper tick is initialized before any fees and the new
    /// lower tick after, both below the price, so the new range's inside value is negative mod 2^256.
    function test_lpFeeGrowthInsideUnderflowsBelowPrice() public {
        openMaker(MAKER_1_OPENER, MAKER_1_HOLDER, 400e6, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, MAKER_1_LIQUIDITY);
        openMaker(MAKER_2_OPENER, MAKER_2_HOLDER, 400e6, 36600, 37500, MAKER_2_LIQUIDITY);

        openTaker(TAKER_1_OPENER, TAKER_1_HOLDER, TAKER_1_MARGIN, 0.2e6);
        assertGt(cumulatives(perp).lpFeeGrowthGlobalX128, 0, "swap must accrue LP fees");

        uint256 posId = openMaker(MAKER_2_OPENER, MAKER_2_HOLDER, 400e6, 37200, 37500, MAKER_2_LIQUIDITY);
        uint256 marginBefore = position(perp, posId).margin;
        collectMakerFees(posId, MAKER_2_HOLDER);
        assertEq(position(perp, posId).margin, marginBefore, "out-of-range maker must earn no LP fees");
    }

    function createFullLpFeeMarket(bytes32 salt) internal {
        vm.prank(CORE_OWNER);
        PROTOCOL_FEE_MANAGER.setProtocolFee(0);
        Modules memory m = modules;
        m.fees = new FlatFees(0, 0, E6, 0, 0, 0);
        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), m, EMA_WINDOW, LATENCY, salt, openWithdrawalConfig()
            )
        );
    }

    /// @dev Opens a taker on the 100% LP-fee market and asserts the fee taken from its margin equals the token1 the
    /// pool moved, i.e. the replayed segment bases sum to |amount1|. Returns the post-swap pool tick.
    function openTakerAssertingLpFeeBase(address opener, address holder, int256 perpDelta, string memory label)
        internal
        returns (int24 tick)
    {
        Position memory taker = position(perp, openTaker(opener, holder, FULL_FEE_TAKER_MARGIN, perpDelta));
        assertEq(FULL_FEE_TAKER_MARGIN - taker.margin, taker.delta.amount1().abs(), label);
        (tick,,,) = perp.poolState();
    }

    function openMaker(
        address opener,
        address holder,
        uint128 margin,
        int24 tickLower,
        int24 tickUpper,
        uint128 liquidity
    ) internal returns (uint256 posId) {
        deal(USDC, opener, margin);
        vm.startPrank(opener);
        USDC.safeApprove(address(perp), margin);
        posId = perp.openMaker(
            OpenMakerParams({
                holder: holder,
                margin: margin,
                tickLower: tickLower,
                tickUpper: tickUpper,
                liquidity: liquidity,
                maxAmt0In: MAX_AMT0_IN,
                maxAmt1In: MAX_AMT1_IN,
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();
    }

    function openTaker(address opener, address holder, uint128 margin, int256 perpDelta)
        internal
        returns (uint256 posId)
    {
        deal(USDC, opener, margin);
        vm.startPrank(opener);
        USDC.safeApprove(address(perp), margin);
        posId = perp.openTaker(
            OpenTakerParams({
                holder: holder,
                margin: margin,
                perpDelta: perpDelta,
                amt1Limit: perpDelta > 0 ? MAX_AMT1_IN : MIN_AMT1_OUT,
                maxTotalFee: boundUSwapFeeAtIndex(perpDelta, MAX_DEFAULT_SWAP_INDEX, E6),
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();
    }

    function collectMakerFees(uint256 posId, address holder) internal {
        vm.prank(holder);
        perp.adjustMaker(
            AdjustMakerParams({
                posId: posId, marginDelta: 0, liquidityDelta: 0, amt0Limit: 0, amt1Limit: 0, deadline: EXPIRE_AFTER
            })
        );
    }

    /// @dev The LP fee is rounded up per replayed segment and the segment bases sum to the swap volume, so it is at
    /// least the fee on the whole volume and exceeds it by at most one atom per additional segment.
    function lpFeeChargedToTaker(Position memory taker, uint256 segments) internal view returns (uint256) {
        uint256 volume = taker.delta.amount1().abs();
        (uint24 creatorFee, uint24 insuranceFee, uint24 lpFee) = FEES.fees(0, PricePair(0, 0), PricePair(0, 0));
        uint256 nonLpFees = volume.fullMulDivUp(creatorFee, E6) + volume.fullMulDivUp(insuranceFee, E6)
            + volume.fullMulDivUp(PROTOCOL_FEE, E6);
        uint256 lpFeeOnVolume = volume.fullMulDivUp(lpFee, E6);
        uint256 lpFeeCharged = TAKER_1_MARGIN - taker.margin - nonLpFees;

        assertGe(lpFeeCharged, lpFeeOnVolume);
        assertLe(lpFeeCharged, lpFeeOnVolume + segments - 1);
        return lpFeeCharged;
    }

    uint128 internal constant REPLAY_TAKER_MARGIN = 200e6;
    int24 internal constant REPLAY_SHARED_TICK = 39300;
    int24[3] internal replayLowers = [int24(38700), 39300, 36870];
    int24[3] internal replayUppers = [int24(39300), 39540, 40950];
    uint128[3] internal replayLiquidities = [uint128(335e6), 335e6, 70e6];
    int24[5] internal replayTicks = [int24(36870), 38700, 39300, 39540, 40950];
    uint256[3] internal replayMakers;
    uint256 internal replayCharged;
    uint256 internal replaySwaps;

    function test_lpFeeReplay_ExactLandingOnSharedTickThenReverse() public {
        setUpReplayMarket("replayLanding");

        (int24 tick, uint160 sqrtPrice,, uint128 liquidity) = perp.poolState();
        assertLt(tick, REPLAY_SHARED_TICK);
        uint160 sharedSqrtPrice = TickMath.getSqrtPriceAtTick(REPLAY_SHARED_TICK);
        assertTrue(replaySwap(int256(SqrtPriceMath.getAmount0Delta(sqrtPrice, sharedSqrtPrice, liquidity, false))));
        (tick, sqrtPrice,,) = perp.poolState();
        assertEq(tick, REPLAY_SHARED_TICK, "one-for-zero lands on the tick");
        assertEq(sqrtPrice, sharedSqrtPrice, "one-for-zero lands on the tick price");
        assertReplayInventory();

        assertTrue(replaySwap(-0.1e6));
        assertReplayInventory();
        assertTrue(replaySwap(0.3e6));
        assertReplayInventory();

        (, sqrtPrice,, liquidity) = perp.poolState();
        assertTrue(replaySwap(-int256(SqrtPriceMath.getAmount0Delta(sharedSqrtPrice, sqrtPrice, liquidity, true))));
        (tick, sqrtPrice,,) = perp.poolState();
        assertEq(tick, REPLAY_SHARED_TICK - 1, "zero-for-one landing sets tick - 1");
        assertEq(sqrtPrice, sharedSqrtPrice, "zero-for-one lands on the tick price");
        assertReplayInventory();

        assertTrue(replaySwap(0.05e6));
        assertReplayInventory();
        assertTrue(replaySwap(-0.2e6));
        assertReplayInventory();

        assertReplayFeesConserved();
    }

    function testFuzz_lpFeeReplay_MatchesPoolAndConservesFees(
        int256[8] memory deltas,
        bool[8] memory landOnTick,
        uint32[8] memory elapsed
    ) public {
        setUpReplayMarket("replayFuzz");
        uint256 timestamp = block.timestamp;
        for (uint256 i; i < 8; ++i) {
            timestamp += bound(elapsed[i], 0, 6 hours);
            vm.warp(timestamp);
            int256 perpDelta = landOnTick[i] ? replayLandingDelta(deltas[i] >= 0) : bound(deltas[i], -1e6, 1e6);
            if (perpDelta == 0) continue;
            replaySwap(perpDelta);
            assertReplayInventory();
        }
        assertReplayFeesConserved();
    }

    function setUpReplayMarket(bytes32 salt) internal {
        createFullLpFeeMarket(salt);
        for (uint256 i; i < 3; ++i) {
            address maker = address(uint160(0xA0A0000 + i + 1));
            replayMakers[i] = openMaker(maker, maker, 400e6, replayLowers[i], replayUppers[i], replayLiquidities[i]);
        }
    }

    function replayLandingDelta(bool up) internal view returns (int256) {
        (int24 tick, uint160 sqrtPrice,, uint128 liquidity) = perp.poolState();
        if (TickMath.getSqrtPriceAtTick(TickMath.getTickAtSqrtPrice(sqrtPrice)) == sqrtPrice) return 0;
        if (up) {
            for (uint256 i; i < 5; ++i) {
                if (replayTicks[i] > tick) {
                    uint160 target = TickMath.getSqrtPriceAtTick(replayTicks[i]);
                    return int256(SqrtPriceMath.getAmount0Delta(sqrtPrice, target, liquidity, false));
                }
            }
        } else {
            for (uint256 i = 5; i > 0; --i) {
                uint160 target = TickMath.getSqrtPriceAtTick(replayTicks[i - 1]);
                if (target < sqrtPrice) {
                    return -int256(SqrtPriceMath.getAmount0Delta(target, sqrtPrice, liquidity, true));
                }
            }
        }
        return 0;
    }

    function replaySwap(int256 perpDelta) internal returns (bool filled) {
        address opener = address(uint160(0xB0B0000 + ++replaySwaps));
        deal(USDC, opener, REPLAY_TAKER_MARGIN);
        vm.startPrank(opener);
        USDC.safeApprove(address(perp), REPLAY_TAKER_MARGIN);
        try perp.openTaker(
            OpenTakerParams({
                holder: opener,
                margin: REPLAY_TAKER_MARGIN,
                perpDelta: perpDelta,
                amt1Limit: perpDelta > 0 ? type(uint256).max : 0,
                maxTotalFee: type(uint256).max,
                deadline: EXPIRE_AFTER
            })
        ) returns (
            uint256 posId
        ) {
            Position memory taker = position(perp, posId);
            uint256 charged = REPLAY_TAKER_MARGIN - taker.margin;
            assertEq(charged, taker.delta.amount1().abs(), "LP fee base must equal pool quote volume");
            replayCharged += charged;
            filled = true;
        } catch {}
        vm.stopPrank();
    }

    function assertReplayInventory() internal view {
        (, uint160 sqrtPrice,,) = perp.poolState();
        int256 expected;
        for (uint256 i; i < 3; ++i) {
            expected += int256(uint256(replayLiquidities[i]))
            * PerpFundingLogic.inventoryPerLiquidityX96(
                sqrtPrice, TickMath.getSqrtPriceAtTick(replayLowers[i]), TickMath.getSqrtPriceAtTick(replayUppers[i])
            );
        }
        assertEq(perp.fundingState().inventoryX96, expected, "global inventory must equal the sum of maker inventories");
    }

    function assertReplayFeesConserved() internal view {
        uint256 owed;
        for (uint256 i; i < 3; ++i) {
            owed += perp.previewPosition(replayMakers[i]).pendingLpFees;
        }
        assertLe(owed, replayCharged, "makers are owed more LP fees than takers paid");
        assertLe(replayCharged - owed, 12 * (replaySwaps + 3), "LP fee leakage beyond rounding dust");
    }
}
