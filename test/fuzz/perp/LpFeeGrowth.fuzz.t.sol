// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { SqrtPriceMath } from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { ONE_DAY, Q96, Q128, Q192, TICK_SPACING, WAD } from "src/libraries/Constants.sol";
import { SignedFixedPointMathLib } from "src/libraries/SignedFixedPointMathLib.sol";
import { OpenInterest, PositionPreview } from "src/libraries/Structs.sol";
import { WidePriceImpact } from "./../../mocks/PriceImpact.sol";
import { LpFeeGrowthTestBase } from "./../../utils/LpFeeGrowthTestBase.sol";
import { BaseFuzz } from "./../BaseFuzz.sol";

contract LpFeeGrowthFuzzTest is BaseFuzz, LpFeeGrowthTestBase {
    using FixedPointMathLib for *;
    using SignedFixedPointMathLib for int256;

    struct MakerHistory {
        uint256[3] lpGrowthX128;
        int256[3] fundingX64;
    }

    /// @dev Buy depth held back from the capacity ledger: V4 rounding leaves the executable depth a few atoms below.
    uint256 internal constant REPLAY_BUY_DUST = 1000;

    /// @dev The initialized ticks of the replay makers, ascending.
    int24[5] internal replayTicks =
        [MAKER_2_TICK_LOWER, MAKER_1_TICK_LOWER, BOUNDARY_TICK, MAKER_1_TICK_UPPER, MAKER_2_TICK_UPPER];

    function testFuzz_openTaker_LpFeeReplay_MatchesPoolAndConservesFees(
        int256[8] memory deltas,
        bool[8] memory landOnTick,
        uint32[8] memory elapsed
    )
        public
    {
        // Without a price-impact band, the capacity cap alone keeps every swap fillable.
        modules.priceImpact = new WidePriceImpact();
        vm.label(address(modules.priceImpact), "WidePriceImpact");
        setUpReplayPerp();
        MakerHistory memory history;
        uint256 timestamp = block.timestamp;
        uint256 lastSwapTimestamp = timestamp;
        for (uint256 i; i < 8; ++i) {
            timestamp += bound(elapsed[i], 0, 6 hours);
            vm.warp(timestamp);
            int256 perpDelta = landOnTick[i] ? _replayLandingDelta(deltas[i] >= 0) : bound(deltas[i], -1e6, 1e6);
            perpDelta = _replayFillable(perpDelta);
            if (perpDelta == 0) continue;
            (, uint160 beforePrice,,) = perp.poolState();
            _recordFundingInterval(history, beforePrice, timestamp - lastSwapTimestamp);
            replaySwap(perpDelta);
            lastSwapTimestamp = timestamp;
            (, uint160 afterPrice,,) = perp.poolState();
            _recordSwapFees(history, beforePrice, afterPrice);
            assertReplayInventory();
        }
        (, uint160 price,,) = perp.poolState();
        _recordFundingInterval(history, price, timestamp - lastSwapTimestamp);
        for (uint256 i; i < replayMakers.length; ++i) {
            PositionPreview memory preview = perp.previewPosition(replayMakers[i]);
            assertEq(
                preview.pendingLpFees,
                history.lpGrowthX128[i].fullMulDiv(replayLiquidities[i], Q128),
                "maker LP fees differ from replay"
            );
            // The replay uses net exposure. Perp rounds four funding components separately.
            assertApproxEqAbs(preview.pendingFunding, history.fundingX64[i] / int256(1 << 64), 4);
        }
        assertReplayFeesConserved();
    }

    function _recordFundingInterval(MakerHistory memory history, uint160 price, uint256 elapsed) private view {
        if (elapsed == 0) return;
        int256 rate = perp.rates().fundingPerDay;
        int256 funding = rate.sFullMulDiv(int256(elapsed.fullMulDiv(Q96, ONE_DAY)), WAD, false);
        int256 aggregateExposure;
        for (uint256 id = 1; id < perp.nextPosId(); ++id) {
            aggregateExposure += int256(perp.positions(id).delta.amount0()) * int256(Q96);
        }

        int256[3] memory makerExposure;
        uint256 liquidity;
        for (uint256 i; i < replayMakers.length; ++i) {
            uint160 lower = TickMath.getSqrtPriceAtTick(replayLowers[i]);
            uint160 upper = TickMath.getSqrtPriceAtTick(replayUppers[i]);
            uint256 inventory;
            if (price < upper) {
                inventory = replayLiquidities[i] * (Q192 / (price < lower ? lower : price) - Q192 / upper);
            }
            aggregateExposure += int256(inventory);
            makerExposure[i] = int256(inventory) + int256(perp.positions(replayMakers[i]).delta.amount0()) * int256(Q96);
            liquidity += replayLiquidities[i];
        }
        int256 correction = (-aggregateExposure).sFullMulDiv(funding, 1 << 64, true).sFullMulDiv(1, liquidity, true);
        for (uint256 i; i < replayMakers.length; ++i) {
            history.fundingX64[i] += makerExposure[i].sFullMulDiv(funding, Q128, false)
            + correction.sFullMulDiv(int256(uint256(replayLiquidities[i])), 1 << 64, false);
        }
    }

    /// @dev The fixture charges 100% of quote volume as LP fees. Split the volume at ticks and bitmap word
    /// edges to match V4 rounding.
    function _recordSwapFees(MakerHistory memory history, uint160 from, uint160 to) private view {
        bool buy = to > from;
        uint160 low = buy ? from : to;
        uint160 high = buy ? to : from;
        int24 firstTickInWord = (BOUNDARY_TICK / TICK_SPACING / 256) * 256 * TICK_SPACING;
        uint160 wordEdge = TickMath.getSqrtPriceAtTick(buy ? firstTickInWord - TICK_SPACING : firstTickInWord);
        for (uint256 i; i + 1 < replayTicks.length; ++i) {
            uint160 lower = TickMath.getSqrtPriceAtTick(replayTicks[i]);
            uint160 upper = TickMath.getSqrtPriceAtTick(replayTicks[i + 1]);
            uint160 start = low > lower ? low : lower;
            uint160 end = high < upper ? high : upper;
            if (start >= end) continue;
            if (start < wordEdge && wordEdge < end) {
                _recordSegmentFees(history, i, start, wordEdge, buy);
                start = wordEdge;
            }
            _recordSegmentFees(history, i, start, end, buy);
        }
    }

    function _recordSegmentFees(
        MakerHistory memory history,
        uint256 i,
        uint160 start,
        uint160 end,
        bool buy
    )
        private
        view
    {
        uint128 activeLiquidity;
        bool[3] memory active;
        for (uint256 j; j < replayMakers.length; ++j) {
            active[j] = replayLowers[j] <= replayTicks[i] && replayUppers[j] >= replayTicks[i + 1];
            if (active[j]) activeLiquidity += replayLiquidities[j];
        }
        uint256 growth =
            SqrtPriceMath.getAmount1Delta(start, end, activeLiquidity, buy).fullMulDiv(Q128, activeLiquidity);
        for (uint256 j; j < replayMakers.length; ++j) {
            if (active[j]) history.lpGrowthX128[j] += growth;
        }
    }

    /// @dev The swap that lands the pool exactly on the next replay tick up or down, or zero when it already sits on
    /// one.
    function _replayLandingDelta(bool up) internal view returns (int256) {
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

    /// @dev Caps `perpDelta` at the pool depth in its direction that open interest closing that way does not already
    /// claim, which the physical-capacity check enforces, keeping `REPLAY_BUY_DUST` back on buys.
    function _replayFillable(int256 perpDelta) internal view returns (int256) {
        (uint128 longClose, uint128 shortClose) = perp.physicalCloseCapacity();
        OpenInterest memory oi = perp.openInterest();
        if (perpDelta > 0) {
            uint256 room = shortClose - oi.short;
            room = room > REPLAY_BUY_DUST ? room - REPLAY_BUY_DUST : 0;
            return int256(uint256(perpDelta).min(room));
        }
        return -int256(uint256(-perpDelta).min(longClose - oi.long));
    }
}
