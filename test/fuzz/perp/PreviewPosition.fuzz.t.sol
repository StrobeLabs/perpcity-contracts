// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {BaseFuzz} from "../BaseFuzz.sol";

import {PreviewValuationBase} from "../../utils/PreviewValuationBase.sol";
import "src/libraries/Constants.sol";
import "src/libraries/Structs.sol";

contract PreviewPositionFuzzTest is BaseFuzz, PreviewValuationBase {
    // Happy paths

    function testFuzz_previewPosition_MakerValueCoversNetExposure(
        uint16 lowerSeed,
        uint16 widthSeed,
        uint64 liquidity,
        int64[3] memory trades,
        uint16 removeBps
    ) public {
        createValuationMarket();
        int24 tickLower = int24(int256(uint256(bound(lowerSeed, 0, 200)))) * 30 + 36000;
        int24 tickUpper = tickLower + int24(int256(uint256(bound(widthSeed, 1, 100)))) * 30;
        liquidity = uint64(bound(liquidity, 1e7, 2e9));
        uint256 posId = openValuationMaker(tickLower, tickUpper, liquidity, 50_000e6);
        for (uint256 i; i < 3; ++i) {
            int256 perpDelta = bound(int256(trades[i]), -20e6, 20e6);
            if (perpDelta != 0) openValuationTaker(perpDelta);
        }
        uint128 removed = uint128(uint256(liquidity) * bound(removeBps, 0, 9_000) / 10_000);
        if (removed != 0) {
            vm.prank(perp.positionOwner(posId));
            perp.adjustMaker(AdjustMakerParams(posId, 0, -int128(removed), 0, 0, EXPIRE_AFTER));
        }
        assertValuationBounds(posId);
    }
}
