// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {MIN_OPENING_MARGIN, MIN_TICK, MAX_TICK, TICK_SPACING} from "src/libraries/Constants.sol";
import {OpenTakerParams} from "src/libraries/Structs.sol";

import {Base} from "../Base.sol";

abstract contract BaseFuzz is Base {
    uint128 internal constant MAX_FUZZ_MARGIN = 1_000_000e6;

    function _boundMargin(uint128 margin) internal pure returns (uint128) {
        return uint128(_bound(uint256(margin), MIN_OPENING_MARGIN, MAX_FUZZ_MARGIN));
    }

    function _boundPerpDelta(int256 delta, int256 maxAbs) internal pure returns (int256) {
        delta = _bound(delta, -maxAbs, maxAbs);
        if (delta > -2 && delta < 2) delta = delta < 0 ? int256(-2) : int256(2);
        return delta;
    }

    function _alignTick(int24 tick) internal pure returns (int24) {
        int256 v = _bound(int256(tick), int256(MIN_TICK), int256(MAX_TICK));
        int256 spacing = int256(TICK_SPACING);
        int256 aligned = (v / spacing) * spacing;
        if (aligned < int256(MIN_TICK)) aligned += spacing;
        if (aligned > int256(MAX_TICK)) aligned -= spacing;
        return int24(aligned);
    }

    function _boundTickRange(int24 lower, int24 upper) internal pure returns (int24, int24) {
        lower = _alignTick(lower);
        upper = _alignTick(upper);
        if (lower >= upper) {
            int256 next = int256(lower) + int256(TICK_SPACING);
            if (next > int256(MAX_TICK)) {
                upper = lower;
                lower = int24(int256(lower) - int256(TICK_SPACING));
            } else {
                upper = int24(next);
            }
        }
        return (lower, upper);
    }

    /// @dev Taker params with the default fee cap and a loose price limit for either direction.
    function _takerParams(address holder, uint128 margin, int256 perpDelta)
        internal
        pure
        returns (OpenTakerParams memory)
    {
        return OpenTakerParams({
            holder: holder,
            margin: margin,
            perpDelta: perpDelta,
            amt1Limit: perpDelta > 0 ? MAX_AMT1_IN : MIN_AMT1_OUT,
            maxTotalFee: boundUSwapFee(perpDelta),
            deadline: EXPIRE_AFTER
        });
    }
}
