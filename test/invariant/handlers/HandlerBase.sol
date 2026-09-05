// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Setup} from "../Setup.sol";
import {StdUtils} from "forge-std/StdUtils.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {USDC, MIN_TICK, MAX_TICK, TICK_SPACING} from "../../../src/libraries/Constants.sol";
import {TestnetUSDC} from "../../utils/TestnetUSDC.sol";
import {Position, PositionPreview} from "../../../src/libraries/Structs.sol";

abstract contract HandlerBase is Setup, StdUtils {
    /// @dev Set when a handler revert's selector is not on that call's allowlist.
    bool internal unexpectedRevert;

    /// @dev Impersonated sender for the in-flight handler call. Preconditions assign it; `_call` pranks it.
    address internal caller;

    /// @dev Funding the in-flight handler call will settle on its target position, previewed before the call.
    int256 internal pendingFundingBefore;

    uint256 internal constant TICK_INDEX_MAX = uint256(int256((MAX_TICK - MIN_TICK) / TICK_SPACING));

    function _call(address target, bytes memory data) internal returns (bool success, bytes memory returnData) {
        hevm.startPrank(caller);
        (success, returnData) = target.call(data);
        hevm.stopPrank();
        store.recordFundingIndex(perp.cumulatives().fundingX96);
    }

    function _fundAndApprove(address actor, address spender, uint256 amount) internal {
        uint256 bal = SafeTransferLib.balanceOf(USDC, actor);
        if (bal < amount) {
            hevm.prank(owner);
            TestnetUSDC(USDC).mint(actor, amount - bal);
        }
        hevm.startPrank(actor);
        SafeTransferLib.safeApprove(USDC, spender, amount);
        hevm.stopPrank();
    }

    /// @dev Snapshots the funding a write path settles on `posId` before it resets the position's checkpoint.
    /// The preview accrues with the same beacon read as the write path, so if it reverts the call reverts too.
    function _snapshotPendingFunding(uint256 posId) internal {
        try perp.previewPosition(posId) returns (PositionPreview memory pv) {
            pendingFundingBefore = pv.pendingFunding;
        } catch {
            pendingFundingBefore = 0;
        }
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
        uint256 idx = _bound(uint256(uint24(raw)), 0, TICK_INDEX_MAX);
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
}
