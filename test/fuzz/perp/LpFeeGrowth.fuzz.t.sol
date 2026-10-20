// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {WidePriceImpact} from "../../utils/PerpTestModules.sol";
import {BaseFuzz} from "../BaseFuzz.sol";

import {LpFeeGrowthTestBase} from "../../utils/LpFeeGrowthTestBase.sol";
import "src/libraries/Constants.sol";
import "src/libraries/Structs.sol";

contract LpFeeGrowthFuzzTest is BaseFuzz, LpFeeGrowthTestBase {
    function testFuzz_lpFeeReplay_MatchesPoolAndConservesFees(
        int256[8] memory deltas,
        bool[8] memory landOnTick,
        uint32[8] memory elapsed
    ) public {
        // Without a price-impact band, the capacity cap alone keeps every swap fillable.
        modules.priceImpact = new WidePriceImpact();
        setUpReplayMarket();
        uint256 timestamp = block.timestamp;
        for (uint256 i; i < 8; ++i) {
            timestamp += bound(elapsed[i], 0, 6 hours);
            vm.warp(timestamp);
            int256 perpDelta = landOnTick[i] ? replayLandingDelta(deltas[i] >= 0) : bound(deltas[i], -1e6, 1e6);
            perpDelta = replayFillable(perpDelta);
            if (perpDelta == 0) continue;
            replaySwap(perpDelta);
            assertReplayInventory();
        }
        assertReplayFeesConserved();
    }
}
