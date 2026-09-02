// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {PerpHandler} from "../handlers/PerpHandler.sol";
import {USDC} from "../../../src/libraries/Constants.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "../../../src/libraries/Structs.sol";

/// @dev Shared invariant predicates.
abstract contract PerpProperties is PerpHandler {
    uint256 internal constant SOLVENCY_ROUNDING_TOLERANCE = 1024;

    /// @dev Solvency: the actual USDC balance must cover the explicit accounting buckets -- totalMargin (the
    /// active collateral pool) plus the fee fund (insurance + creator + protocol fees). A small absolute
    /// tolerance is permitted because fee credits use round-up while protocol fees use round-down, which can
    /// leave tracked obligations a few wei above the literal USDC balance for micro-volume swaps. Any drift
    /// beyond this tolerance is treated as a real bug.
    ///
    /// Note this deliberately compares against totalMargin rather than the sum of stored per-position margins:
    /// stored margins are lazy settlement snapshots, so once handlers settle positions one-sidedly (e.g. a
    /// maker converting after funding/utilization accrued against an unsettled taker) the same accrued flow is
    /// transiently reflected in one position's stored margin but not yet removed from the counterparty's,
    /// making stored-margin sums incomparable to totalMargin or to the USDC balance.
    function property_solvency() internal view returns (bool) {
        uint256 perpUsdc = SafeTransferLib.balanceOf(USDC, address(perp));
        SolvencyState memory solvency = perp.solvencyState();
        FeeFund memory feeFund = perp.feeFund();

        uint256 accounted = uint256(solvency.totalMargin) + uint256(feeFund.insurance) + uint256(feeFund.creatorFees)
            + uint256(feeFund.protocolFees);
        if (accounted <= perpUsdc) return true;
        return accounted - perpUsdc <= SOLVENCY_ROUNDING_TOLERANCE;
    }

    /// @dev The TVL hard cap: accounted custody (perp buckets plus controller escrow) never exceeds the
    /// cap. Ingress reverts above it, everything else moves value between buckets or out of the market,
    /// and the suite's guardian handler never lowers the cap below current TVL -- so the bound holds
    /// globally. The solvency rounding tolerance absorbs micro-volume fee rounding dust.
    function property_accountedTvlWithinCap() internal view returns (bool) {
        return perp.accountedTvl() <= perp.tvlCap() + SOLVENCY_ROUNDING_TOLERANCE;
    }

    /// @dev Capacity bound: open interest never exceeds available capacity.
    function property_capacityGeqOi() internal view returns (bool) {
        OpenInterest memory oi = perp.openInterest();
        Capacity memory cap = perp.capacity();
        return oi.long <= cap.long && oi.short <= cap.short;
    }

    /// @dev Margin ratio ordering: initMr >= liqMr >= backstopMr for every active position.
    function property_marginRatioOrdering() internal view returns (bool) {
        uint256[] memory active = store.activePositions();
        for (uint256 i = 0; i < active.length; i++) {
            Position memory pos = perp.positions(active[i]);
            if (pos.initMarginRatio < pos.liqMarginRatio) return false;
            if (pos.liqMarginRatio < pos.backstopMarginRatio) return false;
        }
        return true;
    }

    /// @dev Active positions must carry exactly the handler-intended owner: the requested holder at open,
    /// or the recipient after a successful backstop. Nothing else may move ownership.
    function property_activePositionsHaveOwners() internal view returns (bool) {
        uint256[] memory active = store.activePositions();
        for (uint256 i = 0; i < active.length; i++) {
            address expected = store.expectedOwner(active[i]);
            if (expected == address(0)) return false;
            if (perp.positionOwner(active[i]) != expected) return false;
        }
        return true;
    }

    /// @dev Active positions must carry positive margin.
    function property_activePositionsHavePositiveMargin() internal view returns (bool) {
        uint256[] memory active = store.activePositions();
        for (uint256 i = 0; i < active.length; i++) {
            if (perp.positions(active[i]).margin == 0) return false;
        }
        return true;
    }

    /// @dev Tick range validity for active positions that are makers.
    function property_tickRangeValid() internal view returns (bool) {
        uint256[] memory active = store.activePositions();
        for (uint256 i = 0; i < active.length; i++) {
            Maker memory maker = perp.makerDetails(active[i]);
            if (maker.liquidity > 0 && maker.tickLower >= maker.tickUpper) return false;
        }
        return true;
    }

    /// @dev Fully exited positions (economically empty at exit time) must have no recorded owner, and their
    /// IDs must never be revived by later operations.
    function property_closedPositionsHaveNoOwner() internal view returns (bool) {
        uint256[] memory closed = store.closedPositions();
        for (uint256 i = 0; i < closed.length; i++) {
            if (perp.positionOwner(closed[i]) != address(0)) return false;
        }
        return true;
    }

    /// @dev The instant bucket's availability never exceeds its capacity.
    function property_bucketAvailableLeqCapacity() internal view returns (bool) {
        (uint128 capacity, uint128 available,,) = controller.rateLimit();
        return available <= capacity;
    }

    /// @dev The claim book always reconciles: the sum of pending claims' current amounts equals the
    /// reserved-liability counter, through creations, reductions, cancellations, and releases.
    function property_claimBookMatchesReserved() internal view returns (bool) {
        uint256 next = controller.nextClaimId();
        uint256 sumPending = 0;
        for (uint256 id = 1; id < next; id++) {
            (, uint128 currentAmount,,, ClaimStatus status,) = controller.claims(id);
            if (status == ClaimStatus.Pending) sumPending += currentAmount;
        }
        return sumPending == controller.totalReserved();
    }

    /// @dev The controller's USDC balance always covers the total reserved for pending claims.
    function property_controllerCoversReserved() internal view returns (bool) {
        return SafeTransferLib.balanceOf(USDC, address(controller)) >= controller.totalReserved();
    }

    function property_opensMatchNextPosId() internal view returns (bool) {
        return store.openCallCount() == perp.nextPosId() - initialNextPosId - 100;
    }

    function property_closedSetBounded() internal view returns (bool) {
        return store.closedPositions().length <= store.closeCallCount() + store.liquidateCallCount();
    }

    function property_releasesBounded() internal view returns (bool) {
        return store.releaseCallCount() <= controller.nextClaimId() - 1;
    }

    function property_reducesBounded() internal view returns (bool) {
        uint256 shrunk = 0;
        uint256 nextClaim = controller.nextClaimId();
        for (uint256 id = 1; id < nextClaim; id++) {
            (uint128 originalAmount, uint128 currentAmount,,,,) = controller.claims(id);
            shrunk += originalAmount - currentAmount;
        }
        return store.reduceCallCount() <= shrunk;
    }

    function property_perpUsdcBoundedByIngress() internal view returns (bool) {
        return SafeTransferLib.balanceOf(USDC, address(perp)) <= initialPerpUsdc + store.totalUsdcIn();
    }
}
