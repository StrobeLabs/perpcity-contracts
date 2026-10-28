// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { OpenInterest } from "src/libraries/Structs.sol";

import { BaseFuzz } from "../BaseFuzz.sol";

contract PhysicalCapacityFuzzTest is BaseFuzz {
    uint128 internal constant FUZZ_MAKER_MARGIN = 1000e6;
    uint128 internal constant FUZZ_TAKER_MARGIN = 50e6;

    // Happy paths

    function testFuzz_adjustTaker_ClosesAllOiAfterMakerAddsAndRemovals(uint256 seed) public {
        perp = createWidePerp();
        // Keep the default straddling maker throughout: its depth backs all four trades even after
        // removing 90% of every additional range. At most 0.8 perps open against that baseline.
        openMaker1();
        uint256 makerCount = 2 + seed % 2;
        uint256[] memory makerIds = new uint256[](makerCount);
        for (uint256 i; i < makerCount; ++i) {
            (int24 lower, int24 upper) = _pickRange(_sub(seed, "range", i));
            // Even the widest range is worth less than the $1,000 collateral at this liquidity.
            uint128 liquidity = uint128(_bound(_sub(seed, "liquidity", i), 1e7, 1e8));
            makerIds[i] = openMaker(makerParams(_makerHolder(i), FUZZ_MAKER_MARGIN, lower, upper, liquidity));
        }

        uint256[4] memory takerIds;
        for (uint256 j; j < takerIds.length; ++j) {
            int256 size = int256(_bound(_sub(seed, "size", j), 0.01e6, 0.2e6));
            int256 perpDelta = _sub(seed, "side", j) % 2 == 0 ? size : -size;
            takerIds[j] =
                openTaker(takerParams(perpDelta > 0 ? users.taker1 : users.taker2, FUZZ_TAKER_MARGIN, perpDelta));
        }

        for (uint256 i; i < makerCount; ++i) {
            uint128 liquidity = perp.makerDetails(makerIds[i]).liquidity;
            uint128 removed = uint128(uint256(liquidity) * (1 + _sub(seed, "remove", i) % 9) / 10);
            vm.prank(_makerHolder(i));
            perp.adjustMaker(adjustMakerParams(makerIds[i], 0, -int128(removed)));
            assertEq(perp.makerDetails(makerIds[i]).liquidity, liquidity - removed);
        }

        // Exercise both opening order and reverse order, requiring every full close to succeed.
        for (uint256 k; k < takerIds.length; ++k) {
            uint256 index = seed % 2 == 0 ? k : takerIds.length - 1 - k;
            _closeFull(takerIds[index]);
            assertEq(perp.positionOwner(takerIds[index]), address(0), "position still open");
        }
        assertEq(perp.openInterest(), OpenInterest(0, 0));
    }

    // Helpers

    function _pickRange(uint256 rangeSeed) internal pure returns (int24 tickLower, int24 tickUpper) {
        uint256 choice = rangeSeed % 5;
        if (choice == 0) return (MAKER_2_TICK_LOWER, MAKER_2_TICK_UPPER);
        if (choice == 1) return (MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER);
        if (choice == 2) return (33_000, MAKER_2_TICK_LOWER);
        if (choice == 3) return (MAKER_2_TICK_UPPER, 44_700);
        return (33_000, 44_700);
    }

    function _sub(uint256 seed, string memory tag, uint256 i) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(seed, tag, i)));
    }

    /// @dev The additional makers alternate between maker 1 and maker 2.
    function _makerHolder(uint256 i) internal view returns (address) {
        return i % 2 == 0 ? users.maker1 : users.maker2;
    }

    /// @dev Fully closes a taker as its holder: taker 1 holds the longs and taker 2 the shorts.
    function _closeFull(uint256 posId) internal {
        int256 size = perp.positions(posId).delta.amount0();
        vm.prank(size > 0 ? users.taker1 : users.taker2);
        perp.adjustTaker(adjustTakerParams(posId, 0, -size, true));
    }
}
