// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {GasOptimizationEquivalenceFixture} from "./GasOptimizationEquivalence.t.sol";
import {LegacyTickTraversal} from "../../utils/LegacyTickTraversal.sol";
import {LegacyUtilizationTraversal} from "../../utils/LegacyUtilizationTraversal.sol";
import {PerpTickLogic} from "src/libraries/PerpTickLogic.sol";
import {PerpUtilizationLogic} from "src/libraries/PerpUtilizationLogic.sol";
import {IPerp} from "src/interfaces/IPerp.sol";
import {Fees} from "src/modules/Fees.sol";
import "src/libraries/Structs.sol";
import "src/libraries/Constants.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {TickBitmap} from "@uniswap/v4-core/src/libraries/TickBitmap.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {Vm} from "forge-std/Vm.sol";

/// @dev Both implementations receive identical pool state and economic checkpoints; only traversal differs.
contract TraversalHarness {
    PerpStorage internal s;
    bool internal immutable legacy;

    constructor(bool legacy_) {
        legacy = legacy_;
    }

    function configure(
        Modules memory modules,
        Cumulatives memory cumls,
        FundingState memory funding,
        OpenInterest memory oi,
        Capacity memory cap,
        UtilizationBand memory band,
        int24[] memory ticks,
        uint256 outside
    ) external {
        s.modules = modules;
        s.cumls = cumls;
        s.fundingState = funding;
        s.oi = oi;
        s.cap = cap;
        s.utilizationBand = band;
        for (uint256 i; i < ticks.length; ++i) {
            s.ticks[ticks[i]].cumlFundingOppX96 = int256(i + 1);
            s.ticks[ticks[i]].cumlFundingDivSqrtPOppX192 = int256(i + 3);
            unchecked {
                s.ticks[ticks[i]].lpFeeGrowthOutsideX128 = outside + i;
            }
        }
    }

    function swap(PoolId poolId, Snapshot memory snap, int24 endTick, uint160 endPrice, bool down, uint128 liquidity)
        external
        returns (SwapFeeTotals memory)
    {
        if (legacy) {
            return LegacyTickTraversal.crossTicksAndAccrueSwapFees(s, poolId, snap, endTick, endPrice, down, liquidity);
        }
        return PerpTickLogic.crossTicksAndAccrueSwapFees(s, poolId, snap, endTick, endPrice, down, liquidity);
    }

    function accrue(PoolId poolId, uint256 longFee, uint256 shortFee) external {
        if (legacy) LegacyUtilizationTraversal.accrue(s, poolId, longFee, shortFee);
        else PerpUtilizationLogic.accrue(s, poolId, longFee, shortFee);
    }

    function refresh(PoolId poolId, Snapshot memory snap) external {
        if (legacy) LegacyUtilizationTraversal.refresh(s, poolId, snap.markPrice, snap.spots, snap.emas);
        else PerpUtilizationLogic.refresh(s, poolId, snap.markPrice, snap.spots, snap.emas, true);
    }

    function digest(int24[] memory ticks) external view returns (bytes32) {
        TickInfo[] memory states = new TickInfo[](ticks.length);
        for (uint256 i; i < ticks.length; ++i) {
            states[i] = s.ticks[ticks[i]];
        }
        return keccak256(abi.encode(s.cumls, s.fundingState, s.cap, s.utilizationBand, states));
    }

    function feeGrowth() external view returns (uint256) {
        return s.cumls.lpFeeGrowthGlobalX128;
    }

    function makerFees(Maker memory maker, int24 currentTick) external view returns (uint256) {
        uint256 lower = s.ticks[maker.tickLower].lpFeeGrowthOutsideX128;
        uint256 upper = s.ticks[maker.tickUpper].lpFeeGrowthOutsideX128;
        uint256 inside;
        unchecked {
            uint256 below = currentTick >= maker.tickLower ? lower : s.cumls.lpFeeGrowthGlobalX128 - lower;
            uint256 above = currentTick < maker.tickUpper ? upper : s.cumls.lpFeeGrowthGlobalX128 - upper;
            inside = s.cumls.lpFeeGrowthGlobalX128 - below - above;
            inside -= maker.lastLpFeeGrowthInsideX128;
        }
        return FixedPointMathLib.fullMulDiv(inside, maker.liquidity, Q128);
    }
}

abstract contract TraversalFixture is GasOptimizationEquivalenceFixture {
    function setUp() public virtual override {
        super.setUp();
        // Nonzero creator/insurance fees and a liquidity-dependent LP fee exercise segment quotes and rounding.
        Fees fees = new Fees(address(this), 1000, 2000, Fees.LpFeeConfig(5000, 100, 20e6, 0, E6), 0.8e18, WAD, WAD, 0);
        vm.prank(perp.governor());
        perp.setFeesModule(fees);
    }

    function _ticks() internal view returns (int24[] memory ticks) {
        ticks = new int24[](makers.length * 2);
        for (uint256 i; i < makers.length; ++i) {
            Maker memory maker = perp.makerDetails(makers[i]);
            ticks[2 * i] = maker.tickLower;
            ticks[2 * i + 1] = maker.tickUpper;
        }
    }

    function _pair(uint256 global, uint256 outside) internal returns (TraversalHarness actual, TraversalHarness old) {
        actual = new TraversalHarness(false);
        old = new TraversalHarness(true);
        Cumulatives memory cumls = perp.cumulatives();
        cumls.lpFeeGrowthGlobalX128 = global;
        cumls.fundingX96 = 1e18;
        cumls.fundingDivSqrtPX192 = 1e25;
        actual.configure(
            perp.modules(),
            cumls,
            perp.fundingState(),
            perp.openInterest(),
            perp.capacity(),
            perp.utilizationBand(),
            _ticks(),
            outside
        );
        old.configure(
            perp.modules(),
            cumls,
            perp.fundingState(),
            perp.openInterest(),
            perp.capacity(),
            perp.utilizationBand(),
            _ticks(),
            outside
        );
    }

    function _snapshot(int24 tick, uint160 price) internal pure returns (Snapshot memory snap) {
        snap.tick = tick;
        snap.sqrtAmmPrice = price;
        snap.spots = PricePair(uint128(FixedPointMathLib.fullMulDiv(price, price, Q96)), uint128(INITIAL_INDEX));
        snap.emas = snap.spots;
        snap.markPrice = INITIAL_INDEX;
    }

    function _liquidityAt(int24 tick) internal view returns (uint128 liquidity) {
        for (uint256 i; i < makers.length; ++i) {
            Maker memory maker = perp.makerDetails(makers[i]);
            if (maker.tickLower <= tick && tick < maker.tickUpper) liquidity += maker.liquidity;
        }
    }

    function _assertLogs(Vm.Log[] memory actual, Vm.Log[] memory old) internal pure {
        assertEq(actual.length, old.length, "event count");
        for (uint256 i; i < actual.length; ++i) {
            assertEq(abi.encode(actual[i].topics), abi.encode(old[i].topics), "event topics");
            assertEq(actual[i].data, old[i].data, "event payload");
        }
    }

    function _assertSwap(int24 start, int24 end, uint256 global, uint256 outside)
        internal
        returns (SwapFeeTotals memory actualFees, uint256 endGrowth)
    {
        return _assertSwap(start, end, global, outside, false);
    }

    function _assertSwap(int24 start, int24 end, uint256 global, uint256 outside, bool sameTickDown)
        internal
        returns (SwapFeeTotals memory actualFees, uint256 endGrowth)
    {
        bool down = end < start || (end == start && sameTickDown);
        uint128 startLiquidity = _liquidityAt(start);
        uint160 startPrice = TickMath.getSqrtPriceAtTick(start);
        uint160 endPrice = TickMath.getSqrtPriceAtTick(end);
        // At an exact downward endpoint V4 records the tick immediately below the boundary.
        int24 endTick = down ? end - 1 : end;
        if (end == start) {
            // At least one quote atom in either direction, including a sell's floored output.
            uint160 step = startLiquidity == 0 ? 1 : uint160((Q96 + startLiquidity - 1) / startLiquidity);
            startPrice += 2 * step;
            endPrice += down ? step : 3 * step;
            endTick = start;
        }
        (TraversalHarness actual, TraversalHarness old) = _pair(global, outside);
        Snapshot memory snap = _snapshot(start, startPrice);
        vm.recordLogs();
        actualFees = actual.swap(perp.POOL_ID(), snap, endTick, endPrice, down, startLiquidity);
        Vm.Log[] memory actualLogs = vm.getRecordedLogs();
        vm.recordLogs();
        SwapFeeTotals memory oldFees = old.swap(perp.POOL_ID(), snap, endTick, endPrice, down, startLiquidity);
        Vm.Log[] memory oldLogs = vm.getRecordedLogs();
        assertEq(abi.encode(actualFees), abi.encode(oldFees), "segment fee totals");
        assertEq(actual.digest(_ticks()), old.digest(_ticks()), "funding and tick growth");
        _assertLogs(actualLogs, oldLogs);
        for (uint256 i; i < makers.length; ++i) {
            Maker memory maker = perp.makerDetails(makers[i]);
            assertEq(actual.makerFees(maker, endTick), old.makerFees(maker, endTick), "maker entitlement");
        }
        endGrowth = actual.feeGrowth();
    }

    function _assertPaid(SwapFeeTotals memory fees) internal pure {
        assertGt(fees.lpFeeAmt, 0, "swap must charge LP fees");
        assertGt(fees.creatorFeeNumerator, 0, "swap must charge creator fees");
        assertGt(fees.insuranceFeeNumerator, 0, "swap must charge insurance fees");
    }

    function _assertPaidAndWrappedSwap(int24 start, int24 end, bool sameTickDown) internal {
        uint256 global = type(uint256).max - 1;
        (SwapFeeTotals memory fees, uint256 endGrowth) =
            _assertSwap(start, end, global, type(uint256).max - 2, sameTickDown);
        _assertPaid(fees);
        assertLt(endGrowth, global, "swap fee growth must wrap");
    }

    function _assertUtilization(uint256 global, uint256 outside, uint256 longFee, uint256 shortFee) internal {
        (TraversalHarness actual, TraversalHarness old) = _pair(global, outside);
        vm.recordLogs();
        actual.accrue(perp.POOL_ID(), longFee, shortFee);
        Vm.Log[] memory actualLogs = vm.getRecordedLogs();
        vm.recordLogs();
        old.accrue(perp.POOL_ID(), longFee, shortFee);
        Vm.Log[] memory oldLogs = vm.getRecordedLogs();
        assertEq(actual.digest(_ticks()), old.digest(_ticks()), "allocation growth and outside suffixes");
        _assertLogs(actualLogs, oldLogs);
        (int24 tick, uint160 price,,) = perp.poolState();
        for (uint256 i; i < makers.length; ++i) {
            Maker memory maker = perp.makerDetails(makers[i]);
            assertEq(actual.makerFees(maker, tick), old.makerFees(maker, tick), "maker allocation");
        }
        Snapshot memory snap = _snapshot(tick, price);
        actual.refresh(perp.POOL_ID(), snap);
        old.refresh(perp.POOL_ID(), snap);
        assertEq(actual.digest(_ticks()), old.digest(_ticks()), "scalar capacity walk");
    }
}

contract TraversalEquivalenceTest is TraversalFixture {
    function test_swapReplay_ExactInitializedBoundaries() public {
        int24[] memory ticks = _ticks();
        for (uint256 i; i < ticks.length; ++i) {
            _assertSwap(ticks[i], ticks[i] - TICK_SPACING, 123, 20);
            _assertSwap(ticks[i], ticks[i] + TICK_SPACING, 123, 20);
            _assertSwap(39120, ticks[i], 123, 20);
        }
    }

    function test_swapReplay_SameTickAndSparseBothDirectionsWrap() public {
        Snapshot memory snap = _snapshot(39120, TickMath.getSqrtPriceAtTick(39120));
        (,, uint24 startingFee) = perp.modules().fees.fees(_liquidityAt(39120), snap.spots, snap.emas);
        (,, uint24 downstreamFee) = perp.modules().fees.fees(_liquidityAt(38550), snap.spots, snap.emas);
        assertTrue(startingFee != downstreamFee, "crossing must change the LP fee quote");
        _assertPaidAndWrappedSwap(39120, 39120, false);
        _assertPaidAndWrappedSwap(39120, 39120, true);
        _assertPaidAndWrappedSwap(39120, MIN_TICK + TICK_SPACING, false);
        _assertPaidAndWrappedSwap(39120, MAX_TICK - TICK_SPACING, false);
    }

    function test_utilization_WrappingOutsideGrowthAndZeroRewards() public {
        _assertUtilization(type(uint256).max - 1, type(uint256).max - 2, 5 * Q96, 7 * Q96);
        _assertUtilization(123, 20, 0, 0);
    }

    function test_sameBlockAccrual_SkipsCumulativesEventKeepsRatesEvent() public {
        vm.recordLogs();
        perp.touch();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool sawRates;
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != IPerp.CumulativesAccrued.selector);
            if (logs[i].topics[0] == IPerp.RatesAndEmasRefreshed.selector) sawRates = true;
        }
        assertTrue(sawRates);
    }
}

contract TraversalEquivalenceFuzzTest is TraversalFixture {
    /// forge-config: default.fuzz.runs = 128
    /// forge-config: ci.fuzz.runs = 10000
    function testFuzz_bitmap_CheckedSearchAcrossWords(int24 raw, uint256 word, bool down) public {
        int24 tick = int24(bound(int256(raw), MIN_TICK, MAX_TICK));
        int24 compressed = TickBitmap.compress(tick, TICK_SPACING);
        (int16 wordPos,) = TickBitmap.position(compressed);
        bytes32 stateSlot = keccak256(abi.encode(perp.POOL_ID(), StateLibrary.POOLS_SLOT));
        bytes32 bitmapSlot = bytes32(uint256(stateSlot) + StateLibrary.TICK_BITMAP_OFFSET);
        for (int16 i = -1; i <= 1; ++i) {
            uint256 value = word == 0 ? 0 : uint256(keccak256(abi.encode(word, i)));
            vm.store(address(POOL_MANAGER), keccak256(abi.encode(wordPos + i, bitmapSlot)), bytes32(value));
        }
        BitmapCache memory cache;
        for (uint256 i; i < 8; ++i) {
            (int24 actual, bool actualInit) =
                PerpTickLogic.nextInitializedTickWithinOneWord(perp.POOL_ID(), tick, down, cache);
            (int24 old, bool oldInit) = LegacyTickTraversal.nextInitializedTickWithinOneWord(perp.POOL_ID(), tick, down);
            assertEq(actual, old);
            assertEq(actualInit, oldInit);
            if (old <= MIN_TICK || old >= MAX_TICK) break;
            tick = down ? old - 1 : old;
        }
    }

    /// forge-config: default.fuzz.runs = 64
    /// forge-config: ci.fuzz.runs = 3000
    function testFuzz_swapReplay_FundingFeesAndWrappedGrowth(
        int24 startRaw,
        int24 endRaw,
        uint256 global,
        uint256 outside
    ) public {
        int24 start = int24(bound(int256(startRaw), MIN_TICK + TICK_SPACING, MAX_TICK - TICK_SPACING));
        int24 end = int24(bound(int256(endRaw), MIN_TICK + TICK_SPACING, MAX_TICK - TICK_SPACING));
        // Preserve empty/boundary starts, then ensure every fuzz case also exercises paid segments.
        if (start <= BAND_LOWER || start >= BAND_UPPER) {
            _assertSwap(start, end, global, outside);
            start = int24(bound(int256(startRaw), BAND_LOWER + 1, BAND_UPPER - 1));
        }
        bool wrap = (global & 1) == 0;
        uint256 initialGrowth = wrap ? type(uint256).max - uint64(global) : global;
        (SwapFeeTotals memory fees, uint256 endGrowth) = _assertSwap(start, end, initialGrowth, outside);
        _assertPaid(fees);
        if (wrap) assertLt(endGrowth, initialGrowth, "fuzzed swap fee growth must wrap");
    }

    /// forge-config: default.fuzz.runs = 64
    /// forge-config: ci.fuzz.runs = 3000
    function testFuzz_utilization_EquivalentAllocationAndCapacity(
        uint256 global,
        uint256 outside,
        uint128 longRaw,
        uint128 shortRaw
    ) public {
        _assertUtilization(global, outside, bound(longRaw, 0, 100 * Q96), bound(shortRaw, 0, 100 * Q96));
    }
}
