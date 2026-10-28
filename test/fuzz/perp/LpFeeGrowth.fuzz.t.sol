// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { SqrtPriceMath } from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { OpenInterest } from "src/libraries/Structs.sol";
import { WidePriceImpact } from "./../../mocks/PriceImpact.sol";
import { LpFeeGrowthTestBase } from "./../../utils/LpFeeGrowthTestBase.sol";
import { BaseFuzz } from "./../BaseFuzz.sol";

contract LpFeeGrowthFuzzTest is BaseFuzz, LpFeeGrowthTestBase {
    using FixedPointMathLib for *;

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
        uint256 timestamp = block.timestamp;
        for (uint256 i; i < 8; ++i) {
            timestamp += bound(elapsed[i], 0, 6 hours);
            vm.warp(timestamp);
            int256 perpDelta = landOnTick[i] ? _replayLandingDelta(deltas[i] >= 0) : bound(deltas[i], -1e6, 1e6);
            perpDelta = _replayFillable(perpDelta);
            if (perpDelta == 0) continue;
            replaySwap(perpDelta);
            assertReplayInventory();
        }
        assertReplayFeesConserved();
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
