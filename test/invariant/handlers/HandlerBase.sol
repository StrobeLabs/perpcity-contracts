// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Setup} from "../Setup.sol";
import {IHevm} from "../Hevm.sol";
import {StdUtils} from "forge-std/StdUtils.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {USDC, POOL_MANAGER, MIN_TICK, MAX_TICK, TICK_SPACING} from "../../../src/libraries/Constants.sol";
import {TestnetUSDC} from "../../utils/TestnetUSDC.sol";
import {Cumulatives, Position, PositionPreview, SwapResult} from "../../../src/libraries/Structs.sol";
import {
    BadDebtAccounted,
    ClaimReduced,
    ClaimReleased,
    InstantPayout,
    LossSocialized,
    TakerAdjusted,
    TakerClosed,
    TakerOpened,
    TakerBackstopped,
    UtilizationAccrued,
    UtilizationReserveRealized
} from "../../../src/libraries/Events.sol";

abstract contract HandlerBase is Setup, StdUtils {
    /// @dev Set when a handler revert's selector is not on that call's allowlist.
    bool internal unexpectedRevert;

    /// @dev Impersonated sender for the in-flight handler call. Preconditions assign it; `_call` pranks it.
    address internal caller;

    /// @dev Quote leg and pool claim balance snapshotted before a handler call targets a position; see _settleQuote.
    int256 internal preQuote;
    uint256 internal preClaim1;
    /// @dev Funding the in-flight handler call will settle on its target position; see _settleFunding.
    int256 internal preFunding;

    /// @dev The price-impact band a same-block swap is held to: captured by `_armBandCheck` before a swap-capable
    /// call and scored against the pool's exact post-call sqrt price by `_settleBandCheck`.
    struct BandCheck {
        bool armed;
        uint160 preSqrt;
        uint256 sqrtMin;
        uint256 sqrtMax;
    }

    BandCheck internal pendingBand;

    /// @dev Perp counters snapshotted before every handler call; the never-decrease properties compare against them.
    uint256 internal preNextPosId;
    uint40 internal preLastTouch;
    Cumulatives internal preCumls;

    uint256 internal constant TICK_INDEX_MAX = uint256(int256((MAX_TICK - MIN_TICK) / TICK_SPACING));

    function _call(address target, bytes memory data) internal returns (bool success, bytes memory returnData) {
        preNextPosId = perp.nextPosId();
        preLastTouch = perp.rates().lastTouch;
        preCumls = perp.cumulatives();
        hevm.recordLogs();
        hevm.startPrank(caller);
        (success, returnData) = target.call(data);
        hevm.stopPrank();
        store.observeFunding(perp.cumulatives().fundingX96);
        IHevm.Log[] memory logs = hevm.getRecordedLogs();
        if (success) {
            _recordBadDebtFlows(logs);
            _recordPayouts(logs);
        }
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
                (,, SwapResult memory sr,, uint256 util) =
                    abi.decode(data, (uint256, int128, SwapResult, int256, uint256));
                store.addInsuranceIn(sr.insuranceFeeAmt);
                store.recordTakerUtilization(util);
            } else if (sig == TakerBackstopped.selector) {
                (,,,, uint256 util) = abi.decode(data, (uint256, uint128, address, int256, uint256));
                store.recordTakerUtilization(util);
            } else if (sig == UtilizationReserveRealized.selector) {
                (uint256 amount,,) = abi.decode(data, (uint256, uint256, uint256));
                store.addInsuranceIn(amount);
                store.recordReserveUtilization(amount);
            } else if (sig == UtilizationAccrued.selector) {
                (,,,, uint256 longReward, uint256 shortReward,,) =
                    abi.decode(data, (uint128, uint128, uint128, uint128, uint256, uint256, uint256, uint256));
                store.recordUtilizationAccrual(longReward + shortReward);
            }
        }
    }

    /// @dev Books every accounted USDC exit a successful call reported through the controller: instant payouts,
    /// claim releases, and the refunded part of claim reductions.
    function _recordPayouts(IHevm.Log[] memory logs) internal {
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter != address(controller) || logs[i].topics.length == 0) continue;
            bytes32 sig = logs[i].topics[0];
            bytes memory data = logs[i].data;
            if (sig == InstantPayout.selector) {
                (uint128 amount,) = abi.decode(data, (uint128, uint128));
                store.recordUsdcOut(amount);
            } else if (sig == ClaimReleased.selector) {
                store.recordUsdcOut(abi.decode(data, (uint128)));
            } else if (sig == ClaimReduced.selector) {
                (uint128 oldAmount, uint128 newAmount,,) = abi.decode(data, (uint128, uint128, bytes32, address));
                store.recordUsdcOut(oldAmount - newAmount);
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

    /// @dev Captures the band the next same-block swap is held to. previewPosition settles the market in memory
    /// through the same accrual the write paths use, so its mark is exactly the one the call's accrue produces.
    /// The market's mark-anchored module reads only that mark; the EMAs it ignores are not exposed by the perp and
    /// are passed as zero. With no position to preview, or a beacon too stale to accrue, no swap can succeed
    /// either, so the check stays disarmed.
    function _armBandCheck() internal {
        delete pendingBand;
        (uint256 posId, bool ok) = store.pickPosition(0);
        if (!ok) return;

        uint256 mark;
        try perp.previewPosition(posId) returns (PositionPreview memory preview) {
            mark = preview.markPrice;
        } catch {
            return;
        }

        uint256 ammPrice;
        (, pendingBand.preSqrt, ammPrice,) = perp.poolState();
        (uint256 index,) = beacon.index();
        (pendingBand.sqrtMin, pendingBand.sqrtMax) =
            perp.modules().priceImpact.sqrtPriceBounds(ammPrice, index, 0, 0, mark);
        pendingBand.armed = true;
    }

    /// @dev Scores an armed call's band outcome into the store and disarms. A failed call leaves the pool untouched,
    /// so only successes are scored.
    function _settleBandCheck(bool success) internal {
        BandCheck memory band = pendingBand;
        delete pendingBand;
        if (!band.armed || !success) return;
        (, uint160 postSqrt,,) = perp.poolState();
        store.recordBandCheck(_bandRespected(band, postSqrt));
    }

    /// @dev The band property on the pool's exact sqrt price: a swap that starts inside the band ends inside it;
    /// one that starts outside may only move toward the mark, and never past the far bound.
    function _bandRespected(BandCheck memory band, uint160 postSqrt) internal pure returns (bool) {
        if (band.preSqrt < band.sqrtMin) return postSqrt >= band.preSqrt && postSqrt <= band.sqrtMax;
        if (band.preSqrt > band.sqrtMax) return postSqrt <= band.preSqrt && postSqrt >= band.sqrtMin;
        return postSqrt >= band.sqrtMin && postSqrt <= band.sqrtMax;
    }

    /// @dev The preview shares the write path's beacon read: when it reverts, the call reverts and settles nothing.
    function _snapshotFunding(uint256 posId) internal {
        try perp.previewPosition(posId) returns (PositionPreview memory pv) {
            preFunding = pv.pendingFunding;
        } catch {
            preFunding = 0;
        }
    }

    /// @dev Books the funding a successful call settled into its target position's margin. The write path resets
    /// the position's checkpoint, so the pre-call preview is the only record of it.
    function _settleFunding() internal {
        store.recordSettledFunding(preFunding);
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
