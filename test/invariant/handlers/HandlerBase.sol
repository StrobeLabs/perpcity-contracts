// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Setup} from "../Setup.sol";
import {IHevm} from "../Hevm.sol";
import {StdUtils} from "forge-std/StdUtils.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {USDC, POOL_MANAGER, MIN_TICK, MAX_TICK, TICK_SPACING} from "../../../src/libraries/Constants.sol";
import {TestnetUSDC} from "../../utils/TestnetUSDC.sol";
import {Position, SwapResult} from "../../../src/libraries/Structs.sol";
import {
    BadDebtAccounted,
    LossSocialized,
    TakerAdjusted,
    TakerClosed,
    TakerOpened
} from "../../../src/libraries/Events.sol";

abstract contract HandlerBase is Setup, StdUtils {
    /// @dev Set when a handler revert's selector is not on that call's allowlist.
    bool internal unexpectedRevert;

    /// @dev Impersonated sender for the in-flight handler call. Preconditions assign it; `_call` pranks it.
    address internal caller;

    /// @dev Quote leg and pool claim balance snapshotted before a handler call targets a position; see _settleQuote.
    int256 internal preQuote;
    uint256 internal preClaim1;

    uint256 internal constant TICK_INDEX_MAX = uint256(int256((MAX_TICK - MIN_TICK) / TICK_SPACING));

    function _call(address target, bytes memory data) internal returns (bool success, bytes memory returnData) {
        bool trackPerp = target == address(perp);
        if (trackPerp) hevm.recordLogs();
        hevm.startPrank(caller);
        (success, returnData) = target.call(data);
        hevm.stopPrank();
        if (!trackPerp) return (success, returnData);
        IHevm.Log[] memory logs = hevm.getRecordedLogs();
        if (success) _recordBadDebtFlows(logs);
    }

    /// @dev Records the bad-debt flows a successful Perp call reported (see Store): the deficit and consumed insurance
    /// of each BadDebtAccounted, the haircut of each LossSocialized, and the swap insurance fee in each Taker* event's
    /// SwapResult.
    function _recordBadDebtFlows(IHevm.Log[] memory logs) internal {
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter != address(perp) || logs[i].topics.length == 0) continue;
            bytes32 sig = logs[i].topics[0];
            bytes memory data = logs[i].data;
            if (sig == BadDebtAccounted.selector) {
                (uint256 booked, uint256 insuranceConsumed,,) = abi.decode(data, (uint256, uint256, uint256, uint128));
                store.recordRealization(booked, insuranceConsumed);
            } else if (sig == LossSocialized.selector) {
                (, uint256 feeCharged,) = abi.decode(data, (uint256, uint256, uint128));
                store.addRepaid(feeCharged);
            } else if (sig == TakerOpened.selector) {
                (,, SwapResult memory sr) = abi.decode(data, (uint256, uint128, SwapResult));
                store.addInsuranceIn(sr.insuranceFeeAmt);
            } else if (sig == TakerAdjusted.selector || sig == TakerClosed.selector) {
                (,, SwapResult memory sr,,) = abi.decode(data, (uint256, int128, SwapResult, int256, uint256));
                store.addInsuranceIn(sr.insuranceFeeAmt);
            }
        }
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

    /// @dev Closure is inferred from economic fields, not `positionOwner`.
    function _syncAfterExit(uint256 posId) internal {
        if (_isEconomicallyClosed(posId)) store.closePosition(posId);
    }

    function _isEconomicallyClosed(uint256 posId) internal view returns (bool) {
        Position memory pos = perp.positions(posId);
        return pos.margin == 0 && pos.delta.amount0() == 0 && pos.delta.amount1() == 0
            && perp.makerDetails(posId).liquidity == 0;
    }

    function _snapshotQuote(uint256 posId) internal {
        preQuote = perp.positions(posId).delta.amount1();
        preClaim1 = _claim1();
    }

    /// @dev Books the quote a successful pool-touching call moved without a pool delta behind it, on the two paths
    /// the protocol sanctions only: a full close realizes the position's final leg, and a forced maker conversion
    /// folds negative net margin into the leg, zeroing margin as it does. Any other leftover stays unbooked so it
    /// fails property_tradingInventoryConserved instead of being absorbed into the ghost.
    function _settleQuote(uint256 posId) internal {
        int256 dClaim1 = int256(_claim1()) - int256(preClaim1);
        if (_isEconomicallyClosed(posId)) {
            store.addRealizedQuote(preQuote + dClaim1);
            return;
        }
        Position memory pos = perp.positions(posId);
        bool folded = pos.margin == 0 && pos.delta.amount0() != 0 && perp.makerDetails(posId).liquidity == 0;
        if (folded) store.addNonPoolQuote(pos.delta.amount1() - preQuote - dClaim1);
    }

    /// @dev The Perp's currency1 claim balance; unlockCallback settles every pool delta against it.
    function _claim1() internal view returns (uint256) {
        return POOL_MANAGER.balanceOf(address(perp), perp.CURRENCY_1().toId());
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
