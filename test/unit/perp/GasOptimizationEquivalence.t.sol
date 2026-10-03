// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "src/Perp.sol";
import "src/libraries/Structs.sol";
import "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import {PerpTickLogic} from "src/libraries/PerpTickLogic.sol";
import {PerpUtilizationLogic} from "src/libraries/PerpUtilizationLogic.sol";
import {IPriceImpact} from "src/interfaces/modules/IPriceImpact.sol";
import {Fees as RealFees} from "src/modules/Fees.sol";
import {Funding} from "src/modules/Funding.sol";
import {Pricing as RealPricing} from "src/modules/Pricing.sol";
import {BitMath} from "@uniswap/v4-core/src/libraries/BitMath.sol";
import {LiquidityMath} from "@uniswap/v4-core/src/libraries/LiquidityMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickBitmap} from "@uniswap/v4-core/src/libraries/TickBitmap.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";

/// @dev The band edges are initialized ticks, and the book crosses a bitmap-word boundary.
contract FixedTickBand is IPriceImpact {
    int24 internal immutable LOWER;
    int24 internal immutable UPPER;

    constructor(int24 lower, int24 upper) {
        LOWER = lower;
        UPPER = upper;
    }

    function sqrtPriceBounds(uint256, uint256, uint256, uint256, uint256)
        external
        view
        returns (uint256 sqrtMin, uint256 sqrtMax)
    {
        return (TickMath.getSqrtPriceAtTick(LOWER), TickMath.getSqrtPriceAtTick(UPPER));
    }
}

/// @dev Pre-change utilization walk: a fresh bitmap read on every step, and liquidity is applied when a
/// segment ends on an initialized tick, including a tick that is exactly the band bound.
library LegacyUtilizationWalk {
    using FixedPointMathLib for uint256;

    function capacityX64(PoolId poolId, uint160 bound, bool down) internal view returns (uint256) {
        return _capacity(poolId, bound, down);
    }

    /// @dev `prefixGrowth[i]` is the global fee growth, including the segment that ends on `ticks[i]`, at the first
    /// outside-growth flip. The second flip at `totalGrowth` adds `totalGrowth - prefixGrowth[i]`.
    function crossPrefixes(PoolId poolId, uint160 bound, bool down, uint256 reward)
        internal
        view
        returns (uint256 totalGrowth, int24[] memory ticks, uint256[] memory prefixGrowth)
    {
        uint256 totalX64 = _capacity(poolId, bound, down);
        if (reward == 0 || totalX64 == 0) return (0, new int24[](0), new uint256[](0));
        int24[] memory tickBuf = new int24[](64);
        uint256[] memory prefixBuf = new uint256[](64);
        uint256 count;
        Cursor memory cursor = _cursor(poolId);
        while (down ? cursor.price > bound : cursor.price < bound) {
            Segment memory segment = _advance(poolId, cursor, bound, down);
            totalGrowth += _growth(segment, reward, totalX64);
            if (segment.crossed) {
                tickBuf[count] = segment.tick;
                prefixBuf[count] = totalGrowth;
                ++count;
            }
        }
        ticks = new int24[](count);
        prefixGrowth = new uint256[](count);
        for (uint256 i; i < count; ++i) {
            ticks[i] = tickBuf[i];
            prefixGrowth[i] = prefixBuf[i];
        }
    }

    function _capacity(PoolId poolId, uint160 bound, bool down) private view returns (uint256 totalX64) {
        Cursor memory cursor = _cursor(poolId);
        while (down ? cursor.price > bound : cursor.price < bound) {
            totalX64 += _advance(poolId, cursor, bound, down).capacityX64;
        }
    }

    function _advance(PoolId poolId, Cursor memory cursor, uint160 bound, bool down)
        private
        view
        returns (Segment memory segment)
    {
        (int24 nextTick, bool initialized) = _checkedNext(poolId, cursor.tick, down);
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

    function _growth(Segment memory segment, uint256 reward, uint256 totalX64) private pure returns (uint256) {
        if (segment.liquidity == 0 || segment.capacityX64 == 0) return 0;
        return reward.fullMulDiv(segment.capacityX64, totalX64).fullMulDiv(Q128, segment.liquidity);
    }

    function _cursor(PoolId poolId) private view returns (Cursor memory cursor) {
        (cursor.price, cursor.tick,,) = StateLibrary.getSlot0(POOL_MANAGER, poolId);
        cursor.liquidity = StateLibrary.getLiquidity(POOL_MANAGER, poolId);
    }

    function _checkedNext(PoolId poolId, int24 tick, bool lte) private view returns (int24 next, bool initialized) {
        int24 compressed = TickBitmap.compress(tick, TICK_SPACING);
        if (lte) {
            (int16 wordPos, uint8 bitPos) = TickBitmap.position(compressed);
            uint256 mask = type(uint256).max >> (uint256(type(uint8).max) - bitPos);
            uint256 masked = StateLibrary.getTickBitmap(POOL_MANAGER, poolId, wordPos) & mask;
            initialized = masked != 0;
            next = initialized
                ? (compressed - int24(uint24(bitPos - BitMath.mostSignificantBit(masked)))) * TICK_SPACING
                : (compressed - int24(uint24(bitPos))) * TICK_SPACING;
        } else {
            (int16 wordPos, uint8 bitPos) = TickBitmap.position(++compressed);
            uint256 mask = ~((uint256(1) << bitPos) - 1);
            uint256 masked = StateLibrary.getTickBitmap(POOL_MANAGER, poolId, wordPos) & mask;
            initialized = masked != 0;
            next = initialized
                ? (compressed + int24(uint24(BitMath.leastSignificantBit(masked) - bitPos))) * TICK_SPACING
                : (compressed + int24(uint24(type(uint8).max - bitPos))) * TICK_SPACING;
        }
    }
}

abstract contract GasOptimizationEquivalenceFixture is Base {
    using SafeTransferLib for address;
    using FixedPointMathLib for uint256;

    int24 internal constant BAND_LOWER = 36000;
    int24 internal constant BAND_UPPER = 45000;

    Perp internal perp;
    uint256[] internal makers;

    function setUp() public virtual override {
        super.setUp();
        modules.priceImpact = new FixedTickBand(BAND_LOWER, BAND_UPPER);
        modules.funding = new Funding(address(this), 0, WAD);
        modules.pricing = new RealPricing(address(this), 0);
        modules.fees = new RealFees(address(this), 0, 0, RealFees.LpFeeConfig(0, 0, 1, 0, 1e6), 0.8e18, WAD, WAD, 0);
        vm.prank(CORE_OWNER);
        PROTOCOL_FEE_MANAGER.setProtocolFee(0);
        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER,
                address(marketGovernor),
                modules,
                EMA_WINDOW,
                LATENCY,
                bytes32("gas-equivalence"),
                openWithdrawalConfig()
            )
        );
        deal(USDC, address(this), 10_000_000e6);
        USDC.safeApprove(address(perp), type(uint256).max);

        // Bounds, an interior range, and a range on the other side of a bitmap word (256 * 30 = 7,680 ticks).
        makers.push(_maker(BAND_LOWER, BAND_UPPER));
        makers.push(_maker(39000, 42000));
        makers.push(_maker(37020, 37620));
        makers.push(_maker(43800, BAND_UPPER));
        _taker(0.2e6);
        _taker(-0.15e6);
    }

    function _assertFeesMatchLegacyWalk() internal {
        Cumulatives memory before = perp.cumulatives();
        OpenInterest memory oi = perp.openInterest();
        Capacity memory cap = perp.capacity();
        UtilizationBand memory band = perp.utilizationBand();
        uint256 count = makers.length;
        uint256[] memory feesBefore = new uint256[](count);
        for (uint256 i; i < count; ++i) {
            feesBefore[i] = perp.previewPosition(makers[i]).pendingLpFees;
        }

        vm.warp(block.timestamp + 4 hours);
        perp.touch();

        Cumulatives memory accrued = perp.cumulatives();
        uint256 longFee = accrued.longUtilPaymentsX96 - before.longUtilPaymentsX96;
        uint256 shortFee = accrued.shortUtilPaymentsX96 - before.shortUtilPaymentsX96;
        (uint256 longReward,) = PerpUtilizationLogic.split(longFee, oi.long, cap.long);
        (uint256 shortReward,) = PerpUtilizationLogic.split(shortFee, oi.short, cap.short);
        assertGt(longReward + shortReward, 0);
        assertEq(cap.long, uint128(LegacyUtilizationWalk.capacityX64(perp.POOL_ID(), band.lower, true) >> 64));
        assertEq(cap.short, uint128(LegacyUtilizationWalk.capacityX64(perp.POOL_ID(), band.upper, false) >> 64));

        (uint256 longGrowth, int24[] memory longTicks, uint256[] memory longPrefix) =
            LegacyUtilizationWalk.crossPrefixes(perp.POOL_ID(), band.lower, true, longReward);
        (uint256 shortGrowth, int24[] memory shortTicks, uint256[] memory shortPrefix) =
            LegacyUtilizationWalk.crossPrefixes(perp.POOL_ID(), band.upper, false, shortReward);
        uint256 totalGrowth = longGrowth + shortGrowth;
        assertEq(accrued.lpFeeGrowthGlobalX128 - before.lpFeeGrowthGlobalX128, totalGrowth);

        (int24 currentTick,,,) = perp.poolState();
        for (uint256 i; i < count; ++i) {
            Maker memory maker = perp.makerDetails(makers[i]);
            uint256 lowerDelta = _outsideDelta(maker.tickLower, longGrowth, longTicks, longPrefix)
                + _outsideDelta(maker.tickLower, shortGrowth, shortTicks, shortPrefix);
            uint256 upperDelta = _outsideDelta(maker.tickUpper, longGrowth, longTicks, longPrefix)
                + _outsideDelta(maker.tickUpper, shortGrowth, shortTicks, shortPrefix);
            uint256 belowDelta = currentTick >= maker.tickLower ? lowerDelta : totalGrowth - lowerDelta;
            uint256 aboveDelta = currentTick < maker.tickUpper ? upperDelta : totalGrowth - upperDelta;
            uint256 insideDelta = totalGrowth - belowDelta - aboveDelta;
            uint256 expected = feesBefore[i] + insideDelta.fullMulDiv(maker.liquidity, Q128);
            // One unit: the position fee floors (inside growth x liquidity) once, and this expectation adds the
            // already-floored opening fee to a separately floored delta.
            assertApproxEqAbs(perp.previewPosition(makers[i]).pendingLpFees, expected, 1);
        }
    }

    function _outsideDelta(int24 tick, uint256 totalGrowth, int24[] memory ticks, uint256[] memory prefixGrowth)
        internal
        pure
        returns (uint256 delta)
    {
        for (uint256 i; i < ticks.length; ++i) {
            if (ticks[i] != tick) continue;
            return totalGrowth - prefixGrowth[i];
        }
    }

    function _assertCachedSearch(PoolId poolId, int24 tick, bool down) internal view {
        BitmapCache memory shared;
        for (uint256 i; i < 32; ++i) {
            (int24 cachedNext, bool cachedInit) =
                PerpTickLogic.nextInitializedTickWithinOneWord(poolId, tick, down, shared);
            (int24 freshNext, bool freshInit) = _checkedNext(poolId, tick, down);
            assertEq(cachedNext, freshNext);
            assertEq(cachedInit, freshInit);
            if (freshNext <= MIN_TICK || freshNext >= MAX_TICK) return;
            tick = down ? cachedNext - 1 : cachedNext;
        }
    }

    function _maker(int24 lower, int24 upper) internal returns (uint256) {
        return perp.openMaker(
            OpenMakerParams(
                address(this), 1_000e6, lower, upper, _liquidity(lower, upper), MAX_AMT0_IN, MAX_AMT1_IN, EXPIRE_AFTER
            )
        );
    }

    function _taker(int256 amount) internal returns (uint256) {
        return perp.openTaker(
            OpenTakerParams(
                address(this), 100e6, amount, amount > 0 ? type(uint256).max : 0, type(uint256).max, EXPIRE_AFTER
            )
        );
    }

    function _liquidity(int24 lower, int24 upper) internal pure returns (uint128) {
        return LiquidityAmounts.getLiquidityForAmount1(
            TickMath.getSqrtPriceAtTick(lower), TickMath.getSqrtPriceAtTick(upper), 20e6
        );
    }

    function _checkedNext(PoolId poolId, int24 tick, bool lte) internal view returns (int24 next, bool initialized) {
        int24 compressed = TickBitmap.compress(tick, TICK_SPACING);
        if (lte) {
            (int16 wordPos, uint8 bitPos) = TickBitmap.position(compressed);
            uint256 mask = type(uint256).max >> (uint256(type(uint8).max) - bitPos);
            uint256 masked = StateLibrary.getTickBitmap(POOL_MANAGER, poolId, wordPos) & mask;
            initialized = masked != 0;
            next = initialized
                ? (compressed - int24(uint24(bitPos - BitMath.mostSignificantBit(masked)))) * TICK_SPACING
                : (compressed - int24(uint24(bitPos))) * TICK_SPACING;
        } else {
            (int16 wordPos, uint8 bitPos) = TickBitmap.position(++compressed);
            uint256 mask = ~((uint256(1) << bitPos) - 1);
            uint256 masked = StateLibrary.getTickBitmap(POOL_MANAGER, poolId, wordPos) & mask;
            initialized = masked != 0;
            next = initialized
                ? (compressed + int24(uint24(BitMath.leastSignificantBit(masked) - bitPos))) * TICK_SPACING
                : (compressed + int24(uint24(type(uint8).max - bitPos))) * TICK_SPACING;
        }
    }
}

contract GasOptimizationEquivalenceTest is GasOptimizationEquivalenceFixture {
    using SafeTransferLib for address;

    function test_utilizationFees_MatchLegacyDoubleFlip() public {
        _assertFeesMatchLegacyWalk();
        _taker(0.05e6);
        _assertFeesMatchLegacyWalk();
    }

    function test_bitmapCache_MatchesFreshReadAcrossWords() public view {
        PoolId poolId = perp.POOL_ID();
        (int24 tick,,,) = perp.poolState();
        _assertCachedSearch(poolId, tick, true);
        _assertCachedSearch(poolId, tick, false);
    }

    function test_tickSearch_MatchesCheckedMathAcrossPoolDomain() public view {
        PoolId poolId = perp.POOL_ID();
        for (int24 tick = MIN_TICK;;) {
            (int24 down, bool downInit) = PerpTickLogic.nextInitializedTickWithinOneWord(poolId, tick, true);
            (int24 checkedDown, bool checkedDownInit) = _checkedNext(poolId, tick, true);
            assertEq(down, checkedDown);
            assertEq(downInit, checkedDownInit);
            (int24 up, bool upInit) = PerpTickLogic.nextInitializedTickWithinOneWord(poolId, tick, false);
            (int24 checkedUp, bool checkedUpInit) = _checkedNext(poolId, tick, false);
            assertEq(up, checkedUp);
            assertEq(upInit, checkedUpInit);
            if (tick > MAX_TICK - TICK_SPACING) break;
            tick += TICK_SPACING;
        }
    }

    function test_sameBlockTouch_DoesNotChangeCumulatives() public {
        Cumulatives memory before = perp.cumulatives();
        perp.touch();
        assertEq(keccak256(abi.encode(perp.cumulatives())), keccak256(abi.encode(before)));
    }

    function test_removingLastMaker_RevertsWhileTakerRemains() public {
        Perp market = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER,
                address(marketGovernor),
                modules,
                EMA_WINDOW,
                LATENCY,
                bytes32("gas-equivalence-close"),
                openWithdrawalConfig()
            )
        );
        USDC.safeApprove(address(market), type(uint256).max);
        uint256 makerId = market.openMaker(
            OpenMakerParams(
                address(this), 1_000e6, 38700, 39540, _liquidity(38700, 39540), MAX_AMT0_IN, MAX_AMT1_IN, EXPIRE_AFTER
            )
        );
        market.openTaker(OpenTakerParams(address(this), 100e6, 1, type(uint256).max, type(uint256).max, EXPIRE_AFTER));
        Maker memory maker = market.makerDetails(makerId);
        vm.expectRevert(Errors.LongCloseCapacityExceeded.selector);
        market.adjustMaker(AdjustMakerParams(makerId, 0, -int128(uint128(maker.liquidity)), 0, 0, EXPIRE_AFTER));
    }
}
