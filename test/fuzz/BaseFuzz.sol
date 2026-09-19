// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../Base.sol";
import {MIN_OPENING_MARGIN, MIN_TICK, MAX_TICK, TICK_SPACING, Q96} from "../../src/libraries/Constants.sol";

abstract contract BaseFuzz is Base {
    uint128 internal constant MAX_FUZZ_MARGIN = 1_000_000e6;
    uint128 internal constant MAX_FUZZ_LIQUIDITY = 1e12;
    int256 internal constant MAX_FUZZ_PERP_DELTA = 100e6;
    int256 internal constant MIN_FUZZ_PERP_DELTA = -100e6;

    function _boundMargin(uint128 raw) internal pure returns (uint128) {
        return uint128(_bound(uint256(raw), MIN_OPENING_MARGIN, MAX_FUZZ_MARGIN));
    }

    function _boundExtraMargin(int128 raw) internal pure returns (int128) {
        return int128(_bound(int256(raw), -int256(uint256(MAX_FUZZ_MARGIN)), int256(uint256(MAX_FUZZ_MARGIN))));
    }

    function _boundLiquidity(uint128 raw) internal pure returns (uint128) {
        return uint128(_bound(uint256(raw), 1, MAX_FUZZ_LIQUIDITY));
    }

    function _boundLiquidityDelta(int128 raw) internal pure returns (int128) {
        return int128(_bound(int256(raw), -int256(uint256(MAX_FUZZ_LIQUIDITY)), int256(uint256(MAX_FUZZ_LIQUIDITY))));
    }

    function _boundPerpDelta(int256 raw, int256 maxAbs) internal pure returns (int256 delta) {
        delta = _bound(raw, -maxAbs, maxAbs);
        if (delta > -2 && delta < 2) delta = delta < 0 ? int256(-2) : int256(2);
    }

    function _alignTick(int24 raw) internal pure returns (int24) {
        int256 v = _bound(int256(raw), int256(MIN_TICK), int256(MAX_TICK));
        int256 spacing = int256(TICK_SPACING);
        int256 aligned = (v / spacing) * spacing;
        if (aligned < int256(MIN_TICK)) aligned += spacing;
        if (aligned > int256(MAX_TICK)) aligned -= spacing;
        return int24(aligned);
    }

    function _boundTickRange(int24 lowerRaw, int24 upperRaw) internal pure returns (int24 lower, int24 upper) {
        lower = _alignTick(lowerRaw);
        upper = _alignTick(upperRaw);
        if (lower >= upper) {
            int256 next = int256(lower) + int256(TICK_SPACING);
            if (next > int256(MAX_TICK)) {
                upper = lower;
                lower = int24(int256(lower) - int256(TICK_SPACING));
            } else {
                upper = int24(next);
            }
        }
    }

    function _boundIndex(uint256 raw) internal pure returns (uint256) {
        return _bound(raw, Q96, 1_000 * Q96);
    }

    function _boundDt(uint256 raw) internal pure returns (uint256) {
        return _bound(raw, 1, 30 days);
    }
}
