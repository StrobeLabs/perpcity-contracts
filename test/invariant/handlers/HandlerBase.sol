// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Setup} from "../Setup.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {USDC, MIN_TICK, MAX_TICK, TICK_SPACING} from "../../../src/libraries/Constants.sol";
import {TestnetUSDC} from "../../utils/TestnetUSDC.sol";
import {Position} from "../../../src/libraries/Structs.sol";

abstract contract HandlerBase is Setup {
    /// @dev Set when a handler revert's selector is not on that call's allowlist.
    bool internal unexpectedRevert;

    uint256 private constant INT256_MIN_ABS = uint256(type(int256).max) + 1;
    uint256 internal constant TICK_INDEX_MAX = uint256(int256((MAX_TICK - MIN_TICK) / TICK_SPACING));

    function _call(address caller, address target, bytes memory data)
        internal
        returns (bool success, bytes memory returnData)
    {
        hevm.startPrank(caller);
        (success, returnData) = target.call(data);
        hevm.stopPrank();
    }

    function _fundUsdc(address to, uint256 amount) internal {
        uint256 bal = SafeTransferLib.balanceOf(USDC, to);
        if (bal >= amount) return;
        hevm.prank(owner);
        TestnetUSDC(USDC).mint(to, amount - bal);
    }

    function _fundAndApprove(address actor, address spender, uint256 amount) internal {
        _fundUsdc(actor, amount);
        hevm.startPrank(actor);
        SafeTransferLib.safeApprove(USDC, spender, amount);
        hevm.stopPrank();
    }

    /// @dev Closure is inferred from economic fields, not `positionOwner`.
    function _syncAfterExit(uint256 posId) internal {
        if (_isEconomicallyClosed(posId)) store.closePosition(posId);
    }

    function _isEconomicallyClosed(uint256 posId) internal view returns (bool) {
        Position memory pos = perp.positions(posId);
        return pos.margin == 0 && pos.delta.amount0() == 0 && pos.delta.amount1() == 0
            && perp.makerDetails(posId).liquidity == 0;
    }

    function _boundTick(int24 raw) internal pure returns (int24) {
        uint256 idx = _hbound(uint256(uint24(raw)), 0, TICK_INDEX_MAX);
        return MIN_TICK + int24(uint24(idx * uint256(uint24(TICK_SPACING))));
    }

    function _orderedTicks(int24 tickLowerRaw, int24 tickUpperRaw) internal pure returns (int24 lower, int24 upper) {
        lower = _boundTick(tickLowerRaw);
        upper = _boundTick(tickUpperRaw);
        if (lower > upper) (lower, upper) = (upper, lower);
        if (lower == upper) {
            if (lower <= MAX_TICK - TICK_SPACING) upper = lower + TICK_SPACING;
            else lower = upper - TICK_SPACING;
        }
    }

    function _pickClaimId(uint256 seed) internal view returns (uint256) {
        uint256 next = controller.nextClaimId();
        if (next <= 1) return seed;
        return 1 + (seed % (next - 1));
    }

    function _hbound(uint256 x, uint256 min, uint256 max) internal pure returns (uint256 result) {
        require(min <= max, "HandlerBase _hbound: max is less than min");
        if (x >= min && x <= max) return x;

        uint256 size = max - min + 1;

        if (x <= 3 && size > x) return min + x;
        if (x >= type(uint256).max - 3 && size > type(uint256).max - x) return max - (type(uint256).max - x);

        if (x > max) {
            uint256 diff = x - max;
            uint256 rem = diff % size;
            if (rem == 0) return max;
            result = min + rem - 1;
        } else if (x < min) {
            uint256 diff = min - x;
            uint256 rem = diff % size;
            if (rem == 0) return min;
            result = max - rem + 1;
        }
    }

    function _hboundInt(int256 x, int256 min, int256 max) internal pure returns (int256 result) {
        require(min <= max, "HandlerBase _hboundInt: max is less than min");

        uint256 _x = x < 0 ? (INT256_MIN_ABS - ~uint256(x) - 1) : (uint256(x) + INT256_MIN_ABS);
        uint256 _min = min < 0 ? (INT256_MIN_ABS - ~uint256(min) - 1) : (uint256(min) + INT256_MIN_ABS);
        uint256 _max = max < 0 ? (INT256_MIN_ABS - ~uint256(max) - 1) : (uint256(max) + INT256_MIN_ABS);

        uint256 y = _hbound(_x, _min, _max);

        result = y < INT256_MIN_ABS ? int256(~(INT256_MIN_ABS - y) + 1) : int256(y - INT256_MIN_ABS);
    }
}
