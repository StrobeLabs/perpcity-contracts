// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";

import {Perp} from "src/Perp.sol";
import {MIN_OPENING_MARGIN, MIN_TICK, MAX_TICK, TICK_SPACING, USDC} from "src/libraries/Constants.sol";
import {OpenTakerParams} from "src/libraries/Structs.sol";

import {Base} from "../Base.sol";

abstract contract BaseFuzz is Base {
    using SafeTransferLib for address;

    uint128 internal constant MAX_FUZZ_MARGIN = 1_000_000e6;
    uint128 internal constant MAX_FUZZ_LIQUIDITY = 1e12;

    function _boundMargin(uint128 raw) internal pure returns (uint128) {
        return uint128(_bound(uint256(raw), MIN_OPENING_MARGIN, MAX_FUZZ_MARGIN));
    }

    function _boundLiquidity(uint128 raw) internal pure returns (uint128) {
        return uint128(_bound(uint256(raw), 1, MAX_FUZZ_LIQUIDITY));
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
            amt1Limit: perpDelta > 0 ? MAX_AMT1_IN : 1,
            maxTotalFee: boundUSwapFee(perpDelta),
            deadline: EXPIRE_AFTER
        });
    }

    /// @dev Like `openTaker`, but returns the revert selector instead of reverting. A zero `posId` means failure.
    function _tryOpenTaker(Perp market, OpenTakerParams memory params) internal returns (uint256 posId, bytes4 sel) {
        deal(USDC, params.holder, USDC.balanceOf(params.holder) + params.margin);
        vm.prank(params.holder);
        try market.openTaker(params) returns (uint256 id) {
            posId = id;
        } catch (bytes memory reason) {
            sel = _firstSelector(reason);
        }
    }

    function _firstSelector(bytes memory reason) internal pure returns (bytes4 sel) {
        if (reason.length < 4) return bytes4(0);
        assembly {
            sel := mload(add(reason, 32))
        }
    }

    function _selectorMessage(bytes4 sel) internal pure returns (string memory) {
        return string.concat("unexpected revert selector: ", vm.toString(abi.encodePacked(sel)));
    }
}
