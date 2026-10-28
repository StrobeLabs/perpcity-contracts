// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { TICK_SPACING } from "src/libraries/Constants.sol";

import { PreviewValuationBase } from "../../utils/PreviewValuationBase.sol";
import { BaseFuzz } from "../BaseFuzz.sol";

contract PreviewPositionFuzzTest is BaseFuzz, PreviewValuationBase {
    // Happy paths

    function testFuzz_previewPosition_MakerValueCoversNetExposure(
        uint16 lowerSeed,
        uint16 widthSeed,
        uint64 liquidity,
        int64[3] memory trades,
        uint16 removeBps
    )
        public
    {
        createValuationPerp();
        int24 tickLower = int24(int256(uint256(bound(lowerSeed, 0, 200)))) * TICK_SPACING + 36_000;
        int24 tickUpper = tickLower + int24(int256(uint256(bound(widthSeed, 1, 100)))) * TICK_SPACING;
        liquidity = uint64(bound(liquidity, 1e7, 2e9));
        uint256 posId = openMaker(makerParams(users.maker1, VALUATION_MAKER_MARGIN, tickLower, tickUpper, liquidity));
        for (uint256 i; i < 3; ++i) {
            int256 perpDelta = bound(int256(trades[i]), -20e6, 20e6);
            if (perpDelta != 0) openValuationTaker(perpDelta);
        }
        uint128 removed = uint128(uint256(liquidity) * bound(removeBps, 0, 9000) / 10_000);
        if (removed != 0) {
            vm.prank(users.maker1);
            perp.adjustMaker(adjustMakerParams(posId, 0, -int128(removed)));
        }
        assertValuationBounds(posId);
    }
}
