// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { StdUtils } from "forge-std/StdUtils.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { SafeTransferLib } from "solady/src/utils/SafeTransferLib.sol";
import { IPerp } from "src/interfaces/IPerp.sol";
import { USDC, POOL_MANAGER, MIN_TICK, MAX_TICK, TICK_SPACING } from "src/libraries/Constants.sol";
import {
    Capacity,
    Cumulatives,
    Maker,
    OpenInterest,
    Position,
    PositionPreview,
    UtilizationBand
} from "src/libraries/Structs.sol";
import { TestnetUSDC } from "./../../utils/TestnetUSDC.sol";
import { UtilizationReference } from "./../../utils/UtilizationReference.sol";
import { BandCheck, UtilizationInterval } from "./../Types.sol";
import { FlowAccounting } from "./FlowAccounting.sol";

abstract contract HandlerBase is FlowAccounting, StdUtils {
    using FixedPointMathLib for uint256;

    /// @dev Set when a handler revert's selector is not on that call's allowlist.
    bool internal unexpectedRevert;
    bytes4 internal unexpectedRevertSelector;
    /// @dev Keep this flag set after any over-cap deposit or donation succeeds.
    bool internal ingressCapViolation;

    /// @dev Impersonated sender for the in-flight handler call. Preconditions assign it; `_call` pranks it.
    address internal caller;

    /// @dev Quote leg, maker liquidity, and pool claim balance snapshotted before a handler call targets a position;
    /// see _settleQuote.
    int256 internal preQuote;
    uint128 internal preMakerLiquidity;
    uint256 internal preClaim1;
    /// @dev Funding the in-flight handler call will settle on its target position; see _settleFunding.
    int256 internal preFunding;

    /// @dev The price-impact band a same-block swap is held to: captured by `_armBandCheck` before a swap-capable
    /// call and scored against the pool's exact post-call sqrt price by `_settleBandCheck`.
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
        if (target == address(perp) && block.timestamp != preLastTouch) {
            OpenInterest memory oi = perp.openInterest();
            Capacity memory cap = perp.capacity();
            UtilizationInterval memory interval = _snapshotUtilizationInterval();
            hevm.startPrank(caller);
            (bool accrued,) = address(perp).call(abi.encodeCall(IPerp.touch, ()));
            hevm.stopPrank();
            if (accrued) _recordUtilizationClaims(interval, oi, cap);
        }
        Flow memory flow = _beforeFlow(target, data);
        uint256 ingressCap = flow.ingress == 0 ? 0 : perp.tvlCap();
        hevm.startPrank(caller);
        (success, returnData) = target.call(data);
        hevm.stopPrank();
        store.observeFunding(perp.cumulatives().fundingX96);
        if (success) {
            if (
                flow.ingress != 0
                    && flow.margin + flow.insurance + flow.creatorFees + flow.protocolFees + flow.ingress > ingressCap
            ) ingressCapViolation = true;
            _recordUtilizationFlows(flow);
            if (address(this).code.length == 0) {
                // Constructor startup probe: runtime code is not deployed yet.
                _afterFlow(flow);
            } else {
                try this.checkFlow(flow) { }
                catch {
                    flowMismatch = true;
                }
            }
        }
        if (target == address(perp)) _refreshMakerUtilizationCheckpoints();
    }

    /// @dev Records utilization settled by the requested action; the dedicated touch records maker allocation.
    function _recordUtilizationFlows(Flow memory flow) private {
        bytes4 selector = flow.selector;
        bool settles = selector == IPerp.adjustTaker.selector || selector == IPerp.liquidateTaker.selector
            || selector == IPerp.backstopTaker.selector;
        if (settles) {
            store.recordTakerUtilization(flow.preview.pendingUtil);
            if (flow.preview.pendingReserveUtil != 0) {
                store.addInsuranceIn(flow.preview.pendingReserveUtil);
                store.recordReserveUtilization(flow.preview.pendingReserveUtil);
            }
        }
    }

    /// @dev Snapshots fractional maker contributions before the dedicated touch.
    function _snapshotUtilizationInterval() private view returns (UtilizationInterval memory interval) {
        uint256[] memory active = store.activePositions();
        interval.posIds = new uint256[](active.length);
        interval.longX64 = new uint256[](active.length);
        interval.shortX64 = new uint256[](active.length);

        (, uint160 price,,) = perp.poolState();
        UtilizationBand memory band = perp.utilizationBand();
        for (uint256 i; i < active.length; i++) {
            uint256 posId = active[i];
            Maker memory maker = perp.makerDetails(posId);
            if (maker.liquidity == 0) continue;

            uint256 n = interval.makerCount++;
            interval.posIds[n] = posId;
            (uint256 longPart, uint256 shortPart) = UtilizationReference.capacityX64(maker, price, band);
            interval.longX64[n] = longPart;
            interval.shortX64[n] = shortPart;
            interval.totalLongX64 += longPart;
            interval.totalShortX64 += shortPart;
        }
    }

    struct UtilizationRewards {
        uint256 longFeeX96;
        uint256 shortFeeX96;
        uint256 longReward;
        uint256 shortReward;
        uint256 perSideFloorAllowance;
    }

    /// @dev Compares committed claim deltas with X64 capacity shares; README documents the rounding bound.
    function _recordUtilizationClaims(
        UtilizationInterval memory interval,
        OpenInterest memory oi,
        Capacity memory cap
    )
        private
    {
        Cumulatives memory postCumls = perp.cumulatives();
        UtilizationRewards memory rewards;
        rewards.longFeeX96 = postCumls.longUtilPaymentsX96 - preCumls.longUtilPaymentsX96;
        rewards.shortFeeX96 = postCumls.shortUtilPaymentsX96 - preCumls.shortUtilPaymentsX96;
        if (rewards.longFeeX96 == 0 && rewards.shortFeeX96 == 0) return;

        store.recordUtilizationAccrual();
        (rewards.longReward,) = logic.split(rewards.longFeeX96, oi.long, cap.long);
        (rewards.shortReward,) = logic.split(rewards.shortFeeX96, oi.short, cap.short);
        rewards.perSideFloorAllowance = 4 * interval.makerCount + 3;

        for (uint256 i; i < interval.makerCount; i++) {
            _recordMakerUtilizationClaim(interval, rewards, i);
        }
    }

    function _recordMakerUtilizationClaim(
        UtilizationInterval memory interval,
        UtilizationRewards memory rewards,
        uint256 i
    )
        private
    {
        uint256 checkpoint = store.makerUtilClaimCheckpoint(interval.posIds[i]);
        uint256 actual;
        try perp.previewPosition(interval.posIds[i]) returns (PositionPreview memory preview) {
            if (preview.pendingLpFees < checkpoint) {
                store.recordUtilizationObservationFailure();
                return;
            }
            actual = preview.pendingLpFees - checkpoint;
        } catch {
            store.recordUtilizationObservationFailure();
            return;
        }
        uint256 expected;
        uint256 floorAllowance;
        // Separate side floors and the checkpoint fraction can combine into one claim.
        uint256 upperAllowance;

        if (rewards.longReward != 0 && interval.longX64[i] != 0 && interval.totalLongX64 != 0) {
            expected += rewards.longReward.fullMulDiv(interval.longX64[i], interval.totalLongX64);
            floorAllowance += rewards.perSideFloorAllowance;
            upperAllowance++;
        }
        if (rewards.shortReward != 0 && interval.shortX64[i] != 0 && interval.totalShortX64 != 0) {
            expected += rewards.shortReward.fullMulDiv(interval.shortX64[i], interval.totalShortX64);
            floorAllowance += rewards.perSideFloorAllowance;
            upperAllowance++;
        }

        bool checkLong = interval.longX64[i] == 0 && (rewards.shortFeeX96 == 0 || interval.shortX64[i] == 0);
        bool checkShort = interval.shortX64[i] == 0 && (rewards.longFeeX96 == 0 || interval.longX64[i] == 0);
        bool allocationViolated = !_withinUtilizationBounds(actual, expected, floorAllowance, upperAllowance);
        store.recordMakerUtilization(
            actual,
            floorAllowance,
            checkLong,
            checkLong && actual != 0,
            checkShort,
            checkShort && actual != 0,
            allocationViolated
        );
    }

    /// @dev Absorbs same-call swap fees and settlement into the next interval's baseline.
    function _refreshMakerUtilizationCheckpoints() private {
        if (perp.rates().lastTouch != block.timestamp) return;
        uint256[] memory active = store.activePositions();
        for (uint256 i; i < active.length; i++) {
            uint256 posId = active[i];
            if (perp.makerDetails(posId).liquidity == 0) continue;
            try perp.previewPosition(posId) returns (PositionPreview memory preview) {
                store.setMakerUtilClaimCheckpoint(posId, preview.pendingLpFees);
            } catch {
                store.recordUtilizationObservationFailure();
            }
        }
    }

    function _withinUtilizationBounds(
        uint256 actual,
        uint256 expected,
        uint256 floorAllowance,
        uint256 upperAllowance
    )
        internal
        pure
        returns (bool)
    {
        return actual > expected ? actual - expected <= upperAllowance : expected - actual <= floorAllowance;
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
        preMakerLiquidity = perp.makerDetails(posId).liquidity;
        preClaim1 = _claim1();
    }

    /// @dev Books the quote a successful pool-touching call moved without a pool delta behind it, on the paths the
    /// protocol sanctions only: a full close realizes the position's final leg, a taker that stays open realizes the
    /// quote it folded into margin (QuoteFolded, booked as observed), and a forced maker conversion folds negative net
    /// margin into the leg, zeroing margin as it does. Any other leftover stays unbooked so it fails
    /// property_tradingInventoryConserved instead of being absorbed into the ghost.
    function _settleQuote(uint256 posId) internal {
        int256 dClaim1 = int256(_claim1()) - int256(preClaim1);
        if (_isEconomicallyClosed(posId)) {
            store.addRealizedQuote(preQuote + dClaim1);
            return;
        }
        Position memory pos = perp.positions(posId);
        if (preMakerLiquidity == 0) {
            store.addRealizedQuote(preQuote + dClaim1 - pos.delta.amount1());
            return;
        }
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
        return POOL_MANAGER.balanceOf(address(perp), perp.currency1().toId());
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
