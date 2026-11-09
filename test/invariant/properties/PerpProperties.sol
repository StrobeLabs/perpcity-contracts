// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { Currency } from "@uniswap/v4-core/src/types/Currency.sol";
import { PoolId } from "@uniswap/v4-core/src/types/PoolId.sol";
import { LiquidityAmounts as LiqAmts } from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { SafeTransferLib } from "solady/src/utils/SafeTransferLib.sol";
import { AccountingToken } from "src/AccountingToken.sol";
import {
    USDC,
    POOL_MANAGER,
    MIN_TICK,
    MAX_TICK,
    TICK_SPACING,
    MIN_SWAP_SQRT_PRICE,
    MAX_SWAP_SQRT_PRICE,
    INT_Q96,
    Q96,
    Q192,
    WAD,
    ONE_DAY
} from "src/libraries/Constants.sol";
import { SignedFixedPointMathLib } from "src/libraries/SignedFixedPointMathLib.sol";
import {
    Capacity,
    ClaimStatus,
    Cumulatives,
    FeeFund,
    FundingState,
    Maker,
    OpenInterest,
    Position,
    PositionPreview,
    Rates,
    SolvencyState,
    Taker,
    UtilizationBand
} from "src/libraries/Structs.sol";
import { UtilizationReference } from "./../../utils/UtilizationReference.sol";
import { EnvironmentHandler } from "./../handlers/EnvironmentHandler.sol";
import { PerpHandler } from "./../handlers/PerpHandler.sol";
import { WithdrawalHandler } from "./../handlers/WithdrawalHandler.sol";

abstract contract PerpProperties is PerpHandler, WithdrawalHandler, EnvironmentHandler {
    using FixedPointMathLib for *;
    using SignedFixedPointMathLib for int256;

    uint256 internal constant SOLVENCY_ROUNDING_TOLERANCE = 1024;
    int256 internal constant CLAIM_ROUNDING_TOLERANCE = 1;
    /// @dev Funding dust allowed per settled or pending term (see property_fundingConserved).
    uint256 internal constant FUNDING_ROUNDING_PER_TERM = 4;

    /// @dev Tolerance for the physical-ledger reconciliation, in whole perp atoms. The base term absorbs
    /// the flooring of the two compared values plus sub-atom split dust from maker adds/removals. The
    /// per-swap term bounds pool-favoring swap rounding: each swap's filled amount can differ from the
    /// geometric amount implied by the price move by up to ~1 atom per initialized tick crossed (the range
    /// menu initializes at most a handful of ticks), and the rotation tracks the filled amount while the
    /// reference re-derives the geometric one. Drift beyond this scale is a real accounting bug, not dust.
    uint256 internal constant PHYS_RECON_BASE_TOLERANCE = 2;
    uint256 internal constant PHYS_RECON_PER_SWAP_TOLERANCE = 16;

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
        return perpUsdc == accounted + initialPerpUsdc;
    }

    /// @dev Check new deposits and donations against the cap. A cap reduction may leave existing TVL above it.
    function property_positiveIngressRespectsTvlCap() internal view returns (bool) {
        return !ingressCapViolation;
    }

    /// @dev Economic capacity depends only on current liquidity and the cached strict band.
    function property_economicCapacityMatchesPositions() internal view returns (bool) {
        (, uint160 price,,) = perp.poolState();
        UtilizationBand memory band = perp.utilizationBand();
        uint256 longX64;
        uint256 shortX64;
        uint256[] memory active = store.activePositions();
        for (uint256 i; i < active.length; i++) {
            Maker memory maker = perp.makerDetails(active[i]);
            if (maker.liquidity == 0) continue;
            (uint256 longPart, uint256 shortPart) = UtilizationReference.capacityX64(maker, price, band);
            longX64 += longPart;
            shortX64 += shortPart;
        }
        Capacity memory cap = perp.capacity();
        // Clipped square-root prices exceed 2^64, so each term loses less than two X64 units.
        // Each reachable partition has fewer than 2^63 terms, so it loses less than one atom in total.
        // After flooring, the two sums differ by at most one atom.
        return _reconciles(cap.long, longX64 >> 64, 1) && _reconciles(cap.short, shortX64 >> 64, 1);
    }

    /// @dev Close-liquidity bound: each side's open interest never exceeds the perp the pool can
    /// physically execute in that side's closing direction (mirror of the on-chain _checkPhysicalCapacity).
    function property_physicalCapacityGeqOi() internal view returns (bool) {
        OpenInterest memory oi = perp.openInterest();
        (uint128 longClose, uint128 shortClose) = perp.physicalCloseCapacity();
        return oi.long <= longClose && oi.short <= shortClose;
    }

    /// @dev Reconciliation: the maintained physical close-capacity ledger must match a slow reference
    /// re-derivation over the actual maker-liquidity set at the current AMM price (every unit of pool
    /// liquidity is attributable to an active maker position, since all liquidity enters through
    /// openMaker/adjustMaker). Catches missed credits/debits, wrong crosswise classification, and
    /// unbounded rounding drift in either direction after arbitrary action sequences.
    function property_physicalLedgerMatchesLiveReference() internal view returns (bool) {
        (, uint160 sqrtPrice,,) = perp.poolState();

        uint256 refLongCloseX64;
        uint256 refShortCloseX64;
        uint256[] memory active = store.activePositions();
        for (uint256 i = 0; i < active.length; i++) {
            Maker memory maker = perp.makerDetails(active[i]);
            if (maker.liquidity == 0) continue;
            uint160 sqrtPl = TickMath.getSqrtPriceAtTick(maker.tickLower);
            uint160 sqrtPu = TickMath.getSqrtPriceAtTick(maker.tickUpper);
            // crosswise: perp room below the price backs long closes, perp held above backs short closes
            if (sqrtPrice <= sqrtPl) {
                refShortCloseX64 += UtilizationReference.amount0X64(sqrtPl, sqrtPu, maker.liquidity);
            } else if (sqrtPrice < sqrtPu) {
                refShortCloseX64 += UtilizationReference.amount0X64(sqrtPrice, sqrtPu, maker.liquidity);
                refLongCloseX64 += UtilizationReference.amount0X64(sqrtPl, sqrtPrice, maker.liquidity);
            } else {
                refLongCloseX64 += UtilizationReference.amount0X64(sqrtPl, sqrtPu, maker.liquidity);
            }
        }

        (uint128 longClose, uint128 shortClose) = perp.physicalCloseCapacity();
        uint256 tolerance = PHYS_RECON_BASE_TOLERANCE + PHYS_RECON_PER_SWAP_TOLERANCE * store.swapCount();
        return _reconciles(longClose, refLongCloseX64 >> 64, tolerance)
            && _reconciles(shortClose, refShortCloseX64 >> 64, tolerance);
    }

    /// @dev Second reconciliation, derived from the pool's own tick state instead of the Perp's maker
    /// records: walk every initialized tick through the tick bitmap, fold liquidityNet into the active
    /// liquidity of each tick interval, and price each interval's amount0 on its side of the current price.
    /// Independent of PerpStorage entirely, so a modifyLiquidity/record mismatch cannot hide behind matching
    /// bookkeeping. Also pins the rounding direction: V4 rounds the post-swap sqrt price in the pool's favour
    /// on both buys and sells, which only ever leaves the ledger *under*-reporting long-close depth and
    /// *over*-reporting short-close depth, so beyond flooring dust the opposite sign is an accounting bug.
    function property_physicalLedgerMatchesPoolTraversal() internal view returns (bool) {
        (, uint160 sqrtPrice,,) = perp.poolState();
        (uint256 refLongCloseX64, uint256 refShortCloseX64, bool netsToZero) = _traversePool(perp.poolId(), sqrtPrice);
        if (!netsToZero) return false;
        uint256 refLong = refLongCloseX64 >> 64;
        uint256 refShort = refShortCloseX64 >> 64;

        (uint128 longClose, uint128 shortClose) = perp.physicalCloseCapacity();
        uint256 tolerance = PHYS_RECON_BASE_TOLERANCE + PHYS_RECON_PER_SWAP_TOLERANCE * store.swapCount();
        if (!_reconciles(longClose, refLong, tolerance)) return false;
        if (!_reconciles(shortClose, refShort, tolerance)) return false;
        // Directional bound: the ledger may only under-report long-close and over-report short-close depth.
        if (longClose > refLong + PHYS_RECON_BASE_TOLERANCE) return false;
        if (uint256(shortClose) + PHYS_RECON_BASE_TOLERANCE < refShort) return false;

        OpenInterest memory oi = perp.openInterest();
        (uint256 unfilledLong,) = _unfilledClose(true, oi.long);
        (uint256 unfilledShort, uint256 rounding) = _unfilledClose(false, oi.short);
        uint256 ledgerExcess = shortClose > refShort ? shortClose - refShort : 0;
        return unfilledLong == 0 && unfilledShort <= ledgerExcess + rounding;
    }

    /// @dev Margin ratio ordering: ratios are read live from the module on every gate, so the module's
    /// active tuples (the values every position is judged against) must stay ordered init >= liq >= backstop.
    function property_marginRatioOrdering() internal view returns (bool) {
        (uint24 makerInit, uint24 makerLiq, uint24 makerBackstop) = perp.modules().marginRatios.makerMarginRatios();
        if (makerInit < makerLiq || makerLiq < makerBackstop) return false;
        (uint24 takerInit, uint24 takerLiq, uint24 takerBackstop) = perp.modules().marginRatios.takerMarginRatios();
        return takerInit >= takerLiq && takerLiq >= takerBackstop;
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

    /// @dev Store-active positions may have zero margin (full maker liquidation that converts, or a
    /// remaining-size liquidation that leaves `netMargin == 0`). They must still have residual delta
    /// or liquidity; an economically empty ID should have been closed out of the active set.
    function property_activePositionsHavePositiveMargin() internal view returns (bool) {
        uint256[] memory active = store.activePositions();
        for (uint256 i = 0; i < active.length; i++) {
            if (_isEconomicallyClosed(active[i])) return false;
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
        return store.openCallCount() == perp.nextPosId() - initialNextPosId;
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

    /// @dev Insurance and bad debt never coexist: a loss consumes insurance before any bad debt is booked, and
    /// every insurance inflow repays bad debt before rebuilding the fund.
    function property_badDebtExcludesInsurance() internal view returns (bool) {
        return perp.solvencyState().badDebt == 0 || perp.feeFund().insurance == 0;
    }

    /// @dev Position ids are minted monotonically: nextPosId never moves backwards across a call.
    function property_nextPosIdNeverDecreases() internal view returns (bool) {
        return perp.nextPosId() >= preNextPosId;
    }

    /// @dev Open interest equals the sum of active taker balances.
    function property_oiMatchesPositions() internal view returns (bool) {
        OpenInterest memory oi;
        uint256[] memory active = store.activePositions();
        for (uint256 i = 0; i < active.length; i++) {
            Maker memory maker = perp.makerDetails(active[i]);
            if (maker.liquidity != 0) continue;
            int128 perpBalance = perp.positions(active[i]).delta.amount0();
            if (perpBalance > 0) oi.long += uint128(perpBalance);
            else oi.short += uint128(-perpBalance);
        }
        OpenInterest memory ledgerOi = perp.openInterest();
        return oi.long == ledgerOi.long && oi.short == ledgerOi.short;
    }

    /// @dev Taker charges reconcile with maker and reserve claims within directional rounding bounds.
    function property_utilizationConserved() internal view returns (bool) {
        Cumulatives memory cumls = perp.cumulatives();
        uint256 charges = store.takerUtilSettled();
        uint256 claims = store.makerUtilClaimed() + store.reserveUtilRealized();
        uint256[] memory active = store.activePositions();
        for (uint256 i; i < active.length; i++) {
            if (perp.makerDetails(active[i]).liquidity != 0) continue;
            Position memory pos = perp.positions(active[i]);
            Taker memory taker = perp.takerDetails(active[i]);
            int128 amount = pos.delta.amount0();
            if (amount > 0) {
                charges += uint256(uint128(amount))
                    .fullMulDivUp(cumls.longUtilPaymentsX96 - taker.lastUtilPaymentsX96, Q96);
            } else if (amount < 0) {
                charges += uint256(-int256(amount))
                    .fullMulDivUp(cumls.shortUtilPaymentsX96 - taker.lastUtilPaymentsX96, Q96);
            }
            claims += logic.reserveAccrued(cumls, taker, amount);
        }
        uint256 floorAllowance = 2
            * (store.utilizationAccrualCount() + store.utilizationSettlementCount() + active.length)
            + store.makerUtilFloorAllowance();
        return _withinUtilizationBounds(claims, charges, floorAllowance, store.makerUtilCarryAllowance());
    }

    /// @dev A maker with zero X64 contribution to the isolated utilization side earns exactly zero from that side.
    /// When both sides accrue, exact exclusion is scored for a maker only if its opposite-side contribution is also
    /// zero; combined LP/utilization fee growth cannot otherwise expose the two claims independently.
    function property_zeroCapacityMakersExcludedFromUtilization() internal view returns (bool) {
        return store.longUtilExclusionViolations() == 0 && store.shortUtilExclusionViolations() == 0
            && store.utilizationObservationFailures() == 0;
    }

    /// @dev Every positive-contribution maker's actual claim delta matches its X64 capacity-weighted share within
    /// the explicit per-segment flooring bound. This catches reward swaps between eligible makers even if aggregate
    /// utilization remains conserved.
    function property_makerUtilizationMatchesCapacityShare() internal view returns (bool) {
        return store.makerUtilAllocationViolations() == 0 && store.utilizationObservationFailures() == 0;
    }

    /// @dev All USDC ingress remains in custody or was paid to a recipient.
    function property_usdcConserved() internal view returns (bool) {
        uint256 held =
            SafeTransferLib.balanceOf(USDC, address(perp)) + SafeTransferLib.balanceOf(USDC, address(controller));
        return initialPerpUsdc + store.totalUsdcIn() == held + store.totalUsdcOut();
    }

    /// @dev Surplus claims preserve accounting and pay the requested recipient directly.
    function property_claimSurplusCorrect() internal view returns (bool) {
        return !store.claimSurplusMismatch();
    }

    /// @dev The pool never rests outside the swap band: sells stop at MIN_TICK's price (inclusive) and buys one
    /// below MAX_TICK's, so the tick stays strictly under MAX_TICK, where every allowed maker range is inactive.
    function property_poolPriceWithinSwapBand() internal view returns (bool) {
        (int24 tick, uint160 sqrtPrice,,) = perp.poolState();
        return
            sqrtPrice >= MIN_SWAP_SQRT_PRICE && sqrtPrice <= MAX_SWAP_SQRT_PRICE && tick >= MIN_TICK && tick < MAX_TICK;
    }

    /// @dev Fully exited positions stay economically empty: no margin, no perp or USD leg, no liquidity.
    function property_closedPositionsAreEmpty() internal view returns (bool) {
        uint256[] memory closed = store.closedPositions();
        for (uint256 i = 0; i < closed.length; i++) {
            if (!_isEconomicallyClosed(closed[i])) return false;
        }
        return true;
    }

    /// @dev Maker ranges sit on the tick grid inside the allowed band.
    function property_makerTicksAligned() internal view returns (bool) {
        uint256[] memory active = store.activePositions();
        for (uint256 i = 0; i < active.length; i++) {
            Maker memory maker = perp.makerDetails(active[i]);
            if (maker.liquidity == 0) continue;
            if (maker.tickLower < MIN_TICK || maker.tickUpper > MAX_TICK) return false;
            if (maker.tickLower % TICK_SPACING != 0 || maker.tickUpper % TICK_SPACING != 0) return false;
        }
        return true;
    }

    /// @dev The LP-fee and utilization cumulatives only ever accrue, and lastTouch only ever moves forward.
    function property_cumulativesNeverDecrease() internal view returns (bool) {
        Cumulatives memory cumls = perp.cumulatives();
        return cumls.lpFeeGrowthGlobalX128 >= preCumls.lpFeeGrowthGlobalX128
            && cumls.longUtilPaymentsX96 >= preCumls.longUtilPaymentsX96
            && cumls.shortUtilPaymentsX96 >= preCumls.shortUtilPaymentsX96
            && cumls.longReserveUtilPaymentsX96 >= preCumls.longReserveUtilPaymentsX96
            && cumls.shortReserveUtilPaymentsX96 >= preCumls.shortReserveUtilPaymentsX96
            && perp.rates().lastTouch >= preLastTouch;
    }

    /// @dev Claims are well formed: the releasable amount never exceeds what was escrowed, and the recipient is set.
    function property_claimsWellFormed() internal view returns (bool) {
        uint256 next = controller.nextClaimId();
        for (uint256 id = 1; id < next; id++) {
            (uint128 originalAmount, uint128 currentAmount, address recipient,,,) = controller.claims(id);
            if (currentAmount > originalAmount || recipient == address(0)) return false;
        }
        return true;
    }

    /// @dev Claim lifecycle None -> Pending -> {Completed, Cancelled}, pinned without a pre-state: the next id is
    /// still None and no minted id ever is; Cancelled is exactly "reduced to zero", its only entry, and terminal
    /// because Pending and Completed keep a positive amount; and Completed claims are exactly the released ones,
    /// since release is the only entry and nothing leaves the status.
    function property_claimTransitionsValid() internal view returns (bool) {
        uint256 next = controller.nextClaimId();
        (,,,, ClaimStatus unminted,) = controller.claims(next);
        if (unminted != ClaimStatus.None) return false;
        uint256 completed;
        for (uint256 id = 1; id < next; id++) {
            (, uint128 currentAmount,,, ClaimStatus status,) = controller.claims(id);
            if (status == ClaimStatus.None) return false;
            if ((status == ClaimStatus.Cancelled) != (currentAmount == 0)) return false;
            if (status == ClaimStatus.Completed) completed++;
        }
        return completed == store.releaseCallCount();
    }

    /// @dev Closed never becomes active again: the ids that carry an owner on-chain are exactly the store's active
    /// set. property_activePositionsHaveOwners pins every store-active id to an owner, so an equal count leaves no
    /// room for any other id -- in particular none the store closed -- to hold one.
    function property_closedNeverReactivated() internal view returns (bool) {
        uint256 owned;
        uint256 next = perp.nextPosId();
        for (uint256 id = initialNextPosId; id < next; id++) {
            if (perp.positionOwner(id) != address(0)) owned++;
        }
        return owned == store.activePositions().length;
    }

    function _reconciles(uint256 ledger, uint256 derived, uint256 tolerance) internal pure returns (bool) {
        return ledger > derived ? ledger - derived <= tolerance : derived - ledger <= tolerance;
    }

    /// @dev Test-side mirror of the funding inventory basis.
    function _inventoryPerLiquidityX96(
        uint160 sqrtPrice,
        uint160 sqrtLower,
        uint160 sqrtUpper
    )
        private
        pure
        returns (int256)
    {
        if (sqrtPrice >= sqrtUpper) return 0;
        uint160 effectiveLower = sqrtPrice < sqrtLower ? sqrtLower : sqrtPrice;
        return int256(Q192 / effectiveLower - Q192 / sqrtUpper);
    }

    struct PoolWalk {
        int128 liquidity; // active liquidity between the previous initialized tick and the next one
        int24 prevTick;
        bool started;
        uint256 longCloseX64;
        uint256 shortCloseX64;
    }

    /// @dev Walks the pool's initialized ticks, folding liquidityNet into the active liquidity of each
    /// interval. Returns false in netsToZero if liquidityNet does not sum to zero across all of them.
    function _traversePool(
        PoolId poolId,
        uint160 sqrtPrice
    )
        internal
        view
        returns (uint256 longCloseX64, uint256 shortCloseX64, bool netsToZero)
    {
        int16 minWord = int16((MIN_TICK / TICK_SPACING) >> 8);
        int16 maxWord = int16((MAX_TICK / TICK_SPACING) >> 8);
        PoolWalk memory walk;
        for (int16 word = minWord; word <= maxWord; word++) {
            uint256 bitmap = StateLibrary.getTickBitmap(POOL_MANAGER, poolId, word);
            if (bitmap == 0) continue;
            for (uint256 bit = 0; bit < 256; bit++) {
                if (bitmap & (1 << bit) == 0) continue;
                _visitTick(poolId, sqrtPrice, (int24(word) * 256 + int24(int256(bit))) * TICK_SPACING, walk);
            }
        }
        return (walk.longCloseX64, walk.shortCloseX64, walk.liquidity == 0);
    }

    function _visitTick(PoolId poolId, uint160 sqrtPrice, int24 tick, PoolWalk memory walk) private view {
        if (walk.started && walk.liquidity > 0) {
            (uint256 l, uint256 sh) = _intervalCloseX64(walk.prevTick, tick, uint128(walk.liquidity), sqrtPrice);
            walk.longCloseX64 += l;
            walk.shortCloseX64 += sh;
        }
        (, int128 liquidityNet) = StateLibrary.getTickLiquidity(POOL_MANAGER, poolId, tick);
        walk.liquidity += liquidityNet;
        walk.prevTick = tick;
        walk.started = true;
    }

    /// @dev Crosswise split of one tick interval's amount0 at the current price (see the per-maker reference).
    function _intervalCloseX64(
        int24 tickA,
        int24 tickB,
        uint128 liquidity,
        uint160 sqrtPrice
    )
        internal
        pure
        returns (uint256 longCloseX64, uint256 shortCloseX64)
    {
        uint160 sqrtA = TickMath.getSqrtPriceAtTick(tickA);
        uint160 sqrtB = TickMath.getSqrtPriceAtTick(tickB);
        if (sqrtPrice <= sqrtA) {
            shortCloseX64 = UtilizationReference.amount0X64(sqrtA, sqrtB, liquidity);
        } else if (sqrtPrice < sqrtB) {
            shortCloseX64 = UtilizationReference.amount0X64(sqrtPrice, sqrtB, liquidity);
            longCloseX64 = UtilizationReference.amount0X64(sqrtA, sqrtPrice, liquidity);
        } else {
            longCloseX64 = UtilizationReference.amount0X64(sqrtA, sqrtB, liquidity);
        }
    }

    /// @dev Conservation of aggregated trading PnL.
    function property_tradingInventoryConserved() internal view returns (bool) {
        (, uint160 sqrtP,,) = perp.poolState();
        int256 base;
        int256 quote;
        uint256 lp0;
        uint256 lp1;
        uint256[] memory positions = store.activePositions();
        for (uint256 i = 0; i < positions.length; i++) {
            Position memory pos = perp.positions(positions[i]);
            Maker memory maker = perp.makerDetails(positions[i]);
            if (maker.liquidity == 0) {
                // A taker's exposure is its stored perp and quote balances.
                base += pos.delta.amount0();
                quote += pos.delta.amount1();
            } else {
                // A maker's exposure is those balances plus the inventory currently in its AMM liquidity.
                (uint256 a0, uint256 a1) = LiqAmts.getAmountsForLiquidity(
                    sqrtP,
                    TickMath.getSqrtPriceAtTick(maker.tickLower),
                    TickMath.getSqrtPriceAtTick(maker.tickUpper),
                    maker.liquidity
                );
                base += pos.delta.amount0() + int256(a0);
                quote += pos.delta.amount1();
                lp0 += a0;
                lp1 += a1;
            }
        }

        // Aggregate active base exposure is zero.
        if ((base < 0 ? uint256(-base) : uint256(base)) > SOLVENCY_ROUNDING_TOLERANCE) return false;

        uint256 supply = AccountingToken(Currency.unwrap(perp.currency0())).ACCOUNTING_TOKEN_SUPPLY();
        uint256 c0 = POOL_MANAGER.balanceOf(address(perp), perp.currency0().toId());
        uint256 c1 = POOL_MANAGER.balanceOf(address(perp), perp.currency1().toId());
        // Aggregate active quote exposure plus aggregate realized trading PnL is zero: the stored quote legs, plus
        // the legs closed positions settled into margin, minus the one non-pool fold, equal the USD the pool
        // netted from the Perp. Exact, since every term is an integer the pool returned.
        if (quote + store.realizedQuote() - store.nonPoolQuote() != int256(c1) - int256(supply)) return false;
        // Quote is conserved using the pool inventory that actually exists after the latest trade.
        if (!_near(c0 + lp0, supply)) return false;
        if (!_near(c1 + lp1, supply)) return false;
        return true;
    }

    /// @dev Realized deficits = insurance consumed + outstanding badDebt + cumulative repayments. Deficits, consumed
    /// insurance, and haircut repayments are predicted by FlowAccounting. creditInsurance repays silently, so its
    /// share is what entered the insurance bucket (donations plus swap insurance fees) but neither sits there now
    /// nor was consumed by a deficit.
    function property_realizedDeficitsReconcile() internal view returns (bool) {
        uint256 consumed = store.cumlInsuranceConsumed();
        uint256 insurance = perp.feeFund().insurance;
        if (store.cumlInsuranceIn() < consumed + insurance) return false;
        uint256 repaid = store.cumlBadDebtRepaid() + (store.cumlInsuranceIn() - consumed - insurance);
        return store.cumlRealizedDeficits() == consumed + perp.solvencyState().badDebt + repaid;
    }

    /// @dev Funding cannot create claims; protocol surplus remains within the legacy rounding tolerance.
    function property_fundingConserved() internal view returns (bool) {
        try perp.readBeaconIndex(beacon) { }
        catch {
            return true;
        }

        uint256[] memory active = store.activePositions();
        int256 netFunding = store.settledFunding();
        for (uint256 i = 0; i < active.length; i++) {
            netFunding += perp.previewPosition(active[i]).pendingFunding;
        }
        if (netFunding < -CLAIM_ROUNDING_TOLERANCE) return false;
        if (netFunding <= 0) return true;

        uint256 tolerance = FUNDING_ROUNDING_PER_TERM * (store.fundingSettlementCount() + active.length)
            + _unfundedPerp(active).fullMulDivUp(_fundingTravelX96(), Q96);
        return uint256(netFunding) <= tolerance;
    }

    /// @dev FundingState equals its active-position sums.
    function property_fundingStateMatchesPositions() internal view returns (bool) {
        (, uint160 sqrtPrice,,) = perp.poolState();
        FundingState memory expected;
        uint256[] memory active = store.activePositions();
        for (uint256 i; i < active.length; ++i) {
            expected.baseX96 += int256(perp.positions(active[i]).delta.amount0()) * INT_Q96;

            Maker memory maker = perp.makerDetails(active[i]);
            if (maker.liquidity == 0) continue;
            expected.makerLiquidity += maker.liquidity;
            expected.inventoryX96 += int256(uint256(maker.liquidity))
            * _inventoryPerLiquidityX96(
                sqrtPrice, TickMath.getSqrtPriceAtTick(maker.tickLower), TickMath.getSqrtPriceAtTick(maker.tickUpper)
            );
        }

        FundingState memory actual = perp.fundingState();
        return expected.baseX96 == actual.baseX96 && expected.inventoryX96 == actual.inventoryX96
            && expected.makerLiquidity == actual.makerLiquidity;
    }

    /// @dev Active position equity cannot exceed margin plus recognised bad debt.
    function property_activeEquityCovered() internal view returns (bool) {
        try perp.readBeaconIndex(beacon) { }
        catch {
            return true;
        }

        int256 totalEquity;
        uint256[] memory active = store.activePositions();
        for (uint256 i; i < active.length; i++) {
            totalEquity += perp.previewPosition(active[i]).equity;
        }
        SolvencyState memory solvency = perp.solvencyState();
        int256 backing = int256(uint256(solvency.totalMargin) + uint256(solvency.badDebt));
        return totalEquity <= backing + CLAIM_ROUNDING_TOLERANCE;
    }

    /// @dev Legacy estimate retained only for property_fundingConserved's historical tolerance. The production
    /// funding ledger uses fractional base and inventory plus the global correction instead of this raw estimate.
    function _unfundedPerp(uint256[] memory active) private view returns (uint256) {
        (, uint160 sqrtP,,) = perp.poolState();
        int256 exposure;
        for (uint256 i = 0; i < active.length; i++) {
            exposure += perp.positions(active[i]).delta.amount0();
            Maker memory maker = perp.makerDetails(active[i]);
            if (maker.liquidity == 0) continue;
            (uint256 inventory,) = LiqAmts.getAmountsForLiquidity(
                sqrtP,
                TickMath.getSqrtPriceAtTick(maker.tickLower),
                TickMath.getSqrtPriceAtTick(maker.tickUpper),
                maker.liquidity
            );
            exposure += int256(inventory);
        }
        return exposure.abs() + active.length;
    }

    /// @dev Distance the funding accumulator travelled: what handlers observed after each call, plus what a preview
    /// accrues for the interval since the last touch at the cached rate (mirrors PerpLogic.previewAccrue).
    function _fundingTravelX96() private view returns (uint256) {
        Rates memory rates = perp.rates();
        uint256 dtDays = (block.timestamp - rates.lastTouch).fullMulDiv(Q96, ONE_DAY);
        return store.fundingTravelX96() + int256(rates.fundingPerDay).abs().fullMulDivUp(dtDays, WAD);
    }

    /// @dev Handler reverts must use an allowlisted selector for that call.
    function property_noUnexpectedRevert() internal view returns (bool) {
        return !unexpectedRevert;
    }

    /// @dev Price-impact band, scored per accepted taker swap (see HandlerBase._settleBandCheck): an amm inside the
    /// mark band stays inside; an amm outside only moves toward the mark, never past the far bound.
    function property_priceImpactBandRespected() internal view returns (bool) {
        return store.bandViolations() == 0;
    }

    /// @dev The health denominator is bracketed by the position's own balance sheet at the mark: never below its net
    /// perp exposure or its perp debt, never above the larger of its assets (range inventory plus positive residual
    /// legs) and its liabilities (negative residual legs), each priced once. A range that sold perps holds the proceeds
    /// as USD, so counting the sold perps again double counts them. The debt is a floor because a rally sells every
    /// perp the range still holds. A stale beacon makes previewPosition revert; no action can run then either, so
    /// those positions are skipped.
    function property_valueWithinBalanceSheet() internal view returns (bool) {
        (, uint160 sqrtPrice,,) = perp.poolState();
        uint256[] memory active = store.activePositions();
        for (uint256 i = 0; i < active.length; i++) {
            if (!_valueWithinBalanceSheet(active[i], sqrtPrice)) return false;
        }
        return true;
    }

    function _valueWithinBalanceSheet(uint256 posId, uint160 sqrtPrice) private view returns (bool) {
        PositionPreview memory pv;
        try perp.previewPosition(posId) returns (PositionPreview memory preview) {
            pv = preview;
        } catch {
            return true;
        }
        (uint256 perps, uint256 usd) = _rangeInventory(perp.makerDetails(posId), sqrtPrice);
        Position memory pos = perp.positions(posId);
        int256 a0 = pos.delta.amount0();
        int256 a1 = pos.delta.amount1();

        // Balance sheet at the mark, each leg priced once: the range inventory and any positive residual leg
        // are assets, negative residual legs are debts.
        uint256 perpLeg = a0.abs().fullMulDiv(pv.markPrice, Q96);
        uint256 usdLeg = a1.abs();
        uint256 assets = perps.fullMulDiv(pv.markPrice, Q96) + usd + (a0 > 0 ? perpLeg : 0) + (a1 > 0 ? usdLeg : 0);
        uint256 liabilities = (a0 < 0 ? perpLeg : 0) + (a1 < 0 ? usdLeg : 0);
        uint256 netExposure = (a0 + int256(perps)).abs().fullMulDiv(pv.markPrice, Q96);

        if (pv.value > assets.max(liabilities)) return false;
        if (pv.value + 1 < netExposure) return false;
        if (a0 < 0 && pv.value + 1 < perpLeg) return false;
        return true;
    }

    function _rangeInventory(Maker memory maker, uint160 sqrtPrice) private pure returns (uint256 perps, uint256 usd) {
        if (maker.liquidity == 0) return (0, 0);
        return LiqAmts.getAmountsForLiquidity(
            sqrtPrice,
            TickMath.getSqrtPriceAtTick(maker.tickLower),
            TickMath.getSqrtPriceAtTick(maker.tickUpper),
            maker.liquidity
        );
    }

    /// @dev Return true if a and b are within rounding tolerance from each other.
    function _near(uint256 a, uint256 b) private pure returns (bool) {
        return a >= b ? a - b <= SOLVENCY_ROUNDING_TOLERANCE : b - a <= SOLVENCY_ROUNDING_TOLERANCE;
    }
}
