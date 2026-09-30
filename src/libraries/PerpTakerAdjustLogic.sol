// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerp} from "../interfaces/IPerp.sol";
import {Errors} from "./Errors.sol";
import {INT_MIN_OPENING_MARGIN, INT_Q96} from "./Constants.sol";
import {
    AdjustTakerParams,
    AdmissionLeg,
    ImpactInputs,
    PerpStorage,
    Position,
    Snapshot,
    SwapResult,
    Taker
} from "./Structs.sol";
import {PerpLogic} from "./PerpLogic.sol";
import {PerpAmmLogic} from "./PerpAmmLogic.sol";
import {PerpAdmissionLogic} from "./PerpAdmissionLogic.sol";
import {PerpFundingLogic} from "./PerpFundingLogic.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {BalanceDelta as Delta, toBalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";

/// @dev Taker adjust path, split out so PerpLogic stays under the EIP-170 size limit.
library PerpTakerAdjustLogic {
    using FixedPointMathLib for *;
    using SafeCastLib for *;

    function adjustTaker(PerpStorage storage s, PoolId poolId, AdjustTakerParams calldata p, address owner)
        external
        returns (bool burn)
    {
        Position memory pos = s.positions[p.posId];
        Taker memory taker = s.takers[p.posId];

        Snapshot memory snap = PerpLogic.accrue(s, poolId);

        if (p.marginDelta > 0) PerpLogic.transferMargin(s, p.marginDelta, msg.sender);

        Delta startDelta = pos.delta;
        int128 oldPerp = startDelta.amount0();
        int128 oldQuote = startDelta.amount1();
        int256 targetPerp = int256(oldPerp) + p.perpDelta;
        bool isFlip = oldPerp != 0 && targetPerp != 0 && (oldPerp < 0) != (targetPerp < 0);
        bool isIncrease =
            oldPerp != 0 && targetPerp != 0 && (oldPerp < 0) == (targetPerp < 0) && targetPerp.abs() > oldPerp.abs();

        (ImpactInputs memory impactInputs, uint160 impactAnchorSqrt) = _captureImpact(snap);
        (uint256 preVal, int256 prePnl) = PerpLogic.valPnl(pos.delta, snap.markPrice);

        SwapResult memory sr;
        int256 funding;
        uint256 util;
        int256 preSettledMargin;
        int256 netMargin;
        int256 foldedQuote;

        if (isFlip) {
            // Close hop: impact off. OI → 0 without refreshRatesAndEmas.
            SwapResult memory closeSr =
                PerpAmmLogic.swap(s, poolId, -int256(oldPerp), snap, false, impactAnchorSqrt, impactInputs);
            PerpLogic.updateOpenInterest(s, oldPerp, 0);

            (int256 closeAccruedFees, int256 funding_, uint256 util_) = PerpLogic.takerFeesAccrued(s, taker, pos);
            funding = funding_;
            util = util_;
            uint256 reserveCredit = PerpLogic.realizeReserve(s, p.posId, taker, oldPerp);
            preSettledMargin = pos.margin.toInt256() - closeAccruedFees;
            PerpLogic.removeSwapFeesFromMargin(s, closeSr);
            PerpLogic.removeReserveFromMargin(s, reserveCredit);

            if (p.marginDelta <= 0) PerpLogic.transferMargin(s, p.marginDelta, msg.sender);

            // Fold close equity into margin; inventory goes flat before the open is stored.
            foldedQuote = int256(oldQuote) + int256(closeSr.delta.amount1());
            int256 settledClose = preSettledMargin + p.marginDelta + foldedQuote - closeSr.totalFeeAmt;
            pos.delta = toBalanceDelta(0, 0);
            PerpFundingLogic.clearBase(s.fundingState, pos.fundingBaseX96);
            pos.fundingBaseX96 = 0;

            // Rebuild tick cursor from the post-close pool for the open hop's fee / tick walk only.
            (snap.tick, snap.sqrtAmmPrice, snap.spots.ammPrice) = PerpAmmLogic.poolState(poolId);

            SwapResult memory openSr =
                PerpAmmLogic.swap(s, poolId, targetPerp, snap, true, impactAnchorSqrt, impactInputs);
            PerpLogic.applyTakerSwapState(s, poolId, snap, 0, targetPerp.toInt128(), openSr);
            PerpLogic.removeSwapFeesFromMargin(s, openSr);

            // amt1Limit / maxTotalFee on the signed sum of both hops' quotes, keyed off net perp change.
            PerpLogic._checkTakerAmountLimits(
                toBalanceDelta(
                    (targetPerp - int256(oldPerp)).toInt128(),
                    (closeSr.delta.amount1() + openSr.delta.amount1()).toInt128()
                ),
                p.amt1Limit
            );
            require(
                (closeSr.totalFeeAmt + openSr.totalFeeAmt).toUint256() <= p.maxTotalFee, Errors.MaxTotalFeeExceeded()
            );

            netMargin = settledClose - openSr.totalFeeAmt;
            require(p.marginDelta >= 0 || netMargin >= INT_MIN_OPENING_MARGIN, Errors.MarginTooLow());
            require(netMargin >= 0, Errors.NegativeMargin());

            pos.delta = openSr.delta;
            pos.margin = netMargin.toUint256().toUint128();
            pos.lastCumlFundingX96 = s.cumls.fundingX96;
            PerpFundingLogic.changeBase(s.fundingState, pos, targetPerp * INT_Q96);
            pos = PerpAdmissionLogic.setSingleLeg(pos);
            taker = PerpLogic.currentTaker(s);

            sr = _compositeSwapResult(closeSr, openSr);
            sr.delta = pos.delta - startDelta;

            (uint256 val, int256 realPnl) = PerpLogic.valPnl(pos.delta, snap.markPrice);
            int256 admPnl = PerpAdmissionLogic.admissionPnl(pos, snap.markPrice);
            (uint24 initMr,,) = s.modules.marginRatios.takerMarginRatios();
            PerpLogic._checkActionHealth({
                initMr: initMr,
                repairEligible: false,
                preEquity: preSettledMargin + prePnl,
                preVal: preVal,
                postMargin: netMargin,
                admissionPnl: admPnl,
                realPnl: realPnl,
                postVal: val
            });

            s.positions[p.posId] = pos;
            s.takers[p.posId] = taker;
            emit IPerp.TakerAdjusted(p.posId, owner, p.marginDelta, sr, funding, util, foldedQuote);
            return false;
        }

        // Single-swap path: increase, reduce, margin-only, full close.
        sr = PerpAmmLogic.swap(s, poolId, p.perpDelta, snap, true, impactAnchorSqrt, impactInputs);
        PerpLogic._checkTakerAmountLimits(sr.delta, p.amt1Limit);
        require(sr.totalFeeAmt.toUint256() <= p.maxTotalFee, Errors.MaxTotalFeeExceeded());

        Delta netDelta = pos.delta + sr.delta;
        PerpLogic.applyTakerSwapState(s, poolId, snap, oldPerp, netDelta.amount0(), sr);

        (int256 accruedFees, int256 fundingSingle, uint256 utilSingle) = PerpLogic.takerFeesAccrued(s, taker, pos);
        funding = fundingSingle;
        util = utilSingle;
        uint256 reserveCreditSingle = PerpLogic.realizeReserve(s, p.posId, taker, oldPerp);
        preSettledMargin = pos.margin.toInt256() - accruedFees;
        netMargin = preSettledMargin + p.marginDelta - sr.totalFeeAmt;
        PerpLogic.removeSwapFeesFromMargin(s, sr);
        PerpLogic.removeReserveFromMargin(s, reserveCreditSingle);

        pos.delta = netDelta;
        pos.lastCumlFundingX96 = s.cumls.fundingX96;
        if (p.perpDelta != 0) {
            PerpFundingLogic.changeBase(s.fundingState, pos, int256(sr.delta.amount0()) * INT_Q96);
        }
        taker = PerpLogic.currentTaker(s);

        require(p.marginDelta >= 0 || netMargin >= INT_MIN_OPENING_MARGIN, Errors.MarginTooLow());
        if (p.marginDelta <= 0) PerpLogic.transferMargin(s, p.marginDelta, msg.sender);

        if (pos.delta.amount0() != 0) {
            require(netMargin >= 0, Errors.NegativeMargin());
            pos.margin = netMargin.toUint256().toUint128();

            // Merge the fill into admission legs against the pre-swap inventory, then store the net delta.
            if (isIncrease) {
                pos.delta = startDelta;
                pos = PerpAdmissionLogic.mergeIncrease(
                    pos, AdmissionLeg({amount0: sr.delta.amount0(), amount1: sr.delta.amount1()}), snap.markPrice
                );
                pos.delta = netDelta;
            } else if (p.perpDelta != 0) {
                pos = PerpAdmissionLogic.scaleTowardTarget(pos, oldPerp, netDelta.amount0(), snap.markPrice);
            }
            // Margin-only: legs unchanged.

            (uint256 val, int256 realPnl) = PerpLogic.valPnl(netDelta, snap.markPrice);
            int256 admPnl = PerpAdmissionLogic.admissionPnl(pos, snap.markPrice);
            (uint24 initMr,,) = s.modules.marginRatios.takerMarginRatios();
            bool repairEligible = !isIncrease && !PerpLogic._createsNewExposure(oldPerp, netDelta.amount0())
                && (p.marginDelta >= 0 || netDelta.amount0().abs() < oldPerp.abs());
            PerpLogic._checkActionHealth({
                initMr: initMr,
                repairEligible: repairEligible,
                preEquity: preSettledMargin + prePnl,
                preVal: preVal,
                postMargin: netMargin,
                admissionPnl: admPnl,
                realPnl: realPnl,
                postVal: val
            });

            s.positions[p.posId] = pos;
            s.takers[p.posId] = taker;
            emit IPerp.TakerAdjusted(p.posId, owner, p.marginDelta, sr, funding, util, 0);
        } else {
            pos = PerpAdmissionLogic.clearLegs(pos);
            int256 equity = netMargin + netDelta.amount1();
            require(equity >= 0, Errors.NegativeEquity());
            PerpLogic.closeTaker(s, pos, msg.sender, p.posId, equity.toUint256());
            burn = true;
            emit IPerp.TakerClosed(p.posId, owner, p.marginDelta, sr, funding, util);
        }
    }

    function _captureImpact(Snapshot memory snap)
        private
        pure
        returns (ImpactInputs memory impactInputs, uint160 impactAnchorSqrt)
    {
        impactInputs = ImpactInputs({
            ammPrice: snap.spots.ammPrice,
            index: snap.spots.index,
            emaAmmPrice: snap.emas.ammPrice,
            emaIndex: snap.emas.index,
            markPrice: snap.markPrice
        });
        impactAnchorSqrt = snap.sqrtAmmPrice;
    }

    function _compositeSwapResult(SwapResult memory first, SwapResult memory second)
        private
        pure
        returns (SwapResult memory sr)
    {
        sr.delta = first.delta + second.delta;
        sr.ammPrice = second.ammPrice;
        sr.totalFeeAmt = first.totalFeeAmt + second.totalFeeAmt;
        sr.lpFeeAmt = first.lpFeeAmt + second.lpFeeAmt;
        sr.protocolFeeAmt = first.protocolFeeAmt + second.protocolFeeAmt;
        sr.creatorFeeAmt = first.creatorFeeAmt + second.creatorFeeAmt;
        sr.insuranceFeeAmt = first.insuranceFeeAmt + second.insuranceFeeAmt;
        sr.feeFundFeeAmt = first.feeFundFeeAmt + second.feeFundFeeAmt;
    }
}
