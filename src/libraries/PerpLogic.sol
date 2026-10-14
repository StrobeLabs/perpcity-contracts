// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {BalanceDelta as Delta, toBalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {FixedPointMathLib} from "solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "solady/src/utils/SafeCastLib.sol";
import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";

import {IPerp} from "../interfaces/IPerp.sol";
import {IWithdrawalController} from "../interfaces/IWithdrawalController.sol";
import {IPricing} from "../interfaces/modules/IPricing.sol";
import {
    E6,
    INT_MIN_OPENING_MARGIN,
    MIN_OPENING_MARGIN,
    ONE_DAY,
    Q128,
    Q192,
    Q96,
    Q96_RES,
    USDC,
    WAD
} from "./Constants.sol";
import {Errors} from "./Errors.sol";
import {PerpAmmLogic} from "./PerpAmmLogic.sol";
import {PerpFundingLogic} from "./PerpFundingLogic.sol";
import {PerpUtilizationLogic} from "./PerpUtilizationLogic.sol";
import {SafeBeaconIndex} from "./SafeBeaconIndex.sol";
import {SignedFixedPointMathLib} from "./SignedFixedPointMathLib.sol";
import {
    AdjustTakerParams,
    Cumulatives,
    FeeFund,
    FundingState,
    Maker,
    MakerFunding,
    MoveMakerParams,
    OpenInterest,
    OpenTakerParams,
    PerpStorage,
    PhysicalCapacity,
    Position,
    PricePair,
    Rates,
    Snapshot,
    SwapResult,
    Taker,
    TickInfo
} from "./Structs.sol";

/// @title PerpLogic
/// @notice Settles taker positions, market accrual, and collateral accounting.
library PerpLogic {
    using FixedPointMathLib for *;
    using SignedFixedPointMathLib for *;
    using SafeCastLib for *;
    using SafeTransferLib for address;

    /*//////////////////////////////////////////////////////////////////////////
                                   TAKER ACTIONS
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Opens and settles a taker position after checking admission and closing capacity.
    /// @param s The market storage to update.
    /// @param poolId The market's Uniswap V4 pool ID.
    /// @param p The requested position action.
    /// @return posId The newly allocated position ID.
    function openTaker(PerpStorage storage s, PoolId poolId, OpenTakerParams calldata p)
        external
        returns (uint256 posId)
    {
        require(p.margin >= MIN_OPENING_MARGIN, Errors.MarginTooLow());
        require(p.perpDelta != 0, Errors.ZeroDelta());
        posId = s.nextPosId++;

        Snapshot memory snap = accrue(s, poolId);

        // Transfer margin to this protocol.
        transferMargin(s, p.margin.toInt128(), address(this));

        SwapResult memory sr = PerpAmmLogic.swap(s, poolId, p.perpDelta, snap, false);
        _checkTakerAmountLimits(sr.delta, p.amt1Limit);
        require(sr.totalFeeAmt.toUint256() <= p.maxTotalFee, Errors.MaxTotalFeeExceeded());

        _applyTakerSwapState(s, poolId, snap, 0, sr.delta.amount0(), sr, true);

        int256 netMargin = p.margin.toInt256() - sr.totalFeeAmt;
        require(netMargin >= INT_MIN_OPENING_MARGIN, Errors.MarginTooLow());

        Position memory pos = Position({
            delta: sr.delta, margin: netMargin.toUint256().toUint128(), lastCumlFundingX96: s.cumls.fundingX96
        });
        PerpFundingLogic.changeBase(s.fundingState, sr.delta.amount0());
        s.positions[posId] = pos;
        s.takers[posId] = currentTaker(s, sr.delta.amount0());

        (uint256 val, int256 pnl) = valPnl(sr.delta, snap.markPrice);
        (uint24 initMr,,) = s.modules.marginRatios.takerMarginRatios();
        // There is no prior position to repair, so only the admission branch applies.
        checkActionHealth({
            initMr: initMr,
            repairEligible: false,
            preEquity: 0,
            preVal: 0,
            postMargin: netMargin,
            postPnl: pnl,
            postVal: val
        });

        removeSwapFeesFromMargin(s, sr);
        emit IPerp.TakerOpened(posId, p.holder, p.margin, sr, pos.lastCumlFundingX96);
    }

    /// @dev Settles and adjusts a taker position, closing it when no perp exposure remains.
    /// @param s The market storage to update.
    /// @param poolId The market's Uniswap V4 pool ID.
    /// @param p The requested position action.
    /// @param owner The recorded position owner and payout authority.
    /// @return burn Whether the caller must clear the position owner.
    function adjustTaker(PerpStorage storage s, PoolId poolId, AdjustTakerParams calldata p, address owner)
        external
        returns (bool burn)
    {
        Position memory pos = s.positions[p.posId];
        Taker memory taker = s.takers[p.posId];

        Snapshot memory snap = accrue(s, poolId);

        if (p.marginDelta > 0) transferMargin(s, p.marginDelta, msg.sender);

        int128 oldPerpBalance = pos.delta.amount0();
        int256 newPerpBalance = oldPerpBalance + p.perpDelta;
        SwapResult memory sr;
        int256 closeQuote;
        if (oldPerpBalance != 0 && newPerpBalance != 0 && (oldPerpBalance < 0) != (newPerpBalance < 0)) {
            // A flip closes to zero, then opens the new side, so the closed position's quote is exact. The second
            // swap restarts the tick walk from the post-close pool but keeps the pre-trade spots, so both hops quote
            // fees as one swap would. Its price-impact check is anchored at the intermediate price, which lies
            // between the pre-trade anchor and the final price, so it admits exactly the final prices a single swap
            // would.
            SwapResult memory closeSr = PerpAmmLogic.swap(s, poolId, -int256(oldPerpBalance), snap, false);
            closeQuote = closeSr.delta.amount1();
            (snap.tick, snap.sqrtAmmPrice,) = PerpAmmLogic.poolState(poolId);
            sr = PerpAmmLogic.swap(s, poolId, newPerpBalance, snap, false);
            sr = _addSwapResults(closeSr, sr);
        } else {
            sr = PerpAmmLogic.swap(s, poolId, p.perpDelta, snap, false);
        }
        _checkTakerAmountLimits(sr.delta, p.amt1Limit);
        require(sr.totalFeeAmt.toUint256() <= p.maxTotalFee, Errors.MaxTotalFeeExceeded());

        Delta netDelta = pos.delta + sr.delta;
        _applyTakerSwapState(s, poolId, snap, oldPerpBalance, netDelta.amount0(), sr, p.perpDelta != 0);

        (int256 accruedFees, int256 funding, uint256 util) = takerFeesAccrued(s, taker, pos);
        uint256 reserveCredit = realizeReserve(s, p.posId, taker, pos.delta.amount0());
        int256 preSettledMargin = pos.margin.toInt256() - accruedFees;
        int256 netMargin = preSettledMargin + p.marginDelta - sr.totalFeeAmt;
        removeSwapFeesFromMargin(s, sr);
        removeReserveFromMargin(s, reserveCredit);

        (uint256 preVal, int256 prePnl) = valPnl(pos.delta, snap.markPrice);

        int256 foldedQuote = _foldedQuote(pos.delta, netDelta, closeQuote, sr.delta, prePnl, snap.markPrice, netMargin);
        if (foldedQuote != 0) {
            netMargin += foldedQuote;
            netDelta = toBalanceDelta(netDelta.amount0(), (netDelta.amount1() - foldedQuote).toInt128());
            emit IPerp.QuoteFolded(p.posId, foldedQuote);
        }

        pos.delta = netDelta;
        pos.lastCumlFundingX96 = s.cumls.fundingX96;
        PerpFundingLogic.changeBase(s.fundingState, sr.delta.amount0());

        require(p.marginDelta >= 0 || netMargin >= INT_MIN_OPENING_MARGIN, Errors.MarginTooLow());
        if (p.marginDelta <= 0) transferMargin(s, p.marginDelta, msg.sender);

        if (pos.delta.amount0() != 0) {
            require(netMargin >= 0, Errors.NegativeMargin());
            pos.margin = netMargin.toUint256().toUint128();

            (uint256 val, int256 pnl) = valPnl(netDelta, snap.markPrice);
            (uint24 initMr,,) = s.modules.marginRatios.takerMarginRatios();
            // Any new exposure requires the live initial ratio, and so does any withdrawal. Only a
            // non-increasing exposure change with no withdrawal may use the health-non-worsening branch.
            bool repairEligible = p.marginDelta >= 0 && !_createsNewExposure(oldPerpBalance, netDelta.amount0());
            checkActionHealth({
                initMr: initMr,
                repairEligible: repairEligible,
                preEquity: preSettledMargin + prePnl,
                preVal: preVal,
                postMargin: netMargin,
                postPnl: pnl,
                postVal: val
            });

            s.positions[p.posId] = pos;
            s.takers[p.posId] = currentTaker(s, pos.delta.amount0());
            emit IPerp.TakerAdjusted(
                p.posId, owner, p.marginDelta, sr, funding, util, pos.delta, pos.margin, pos.lastCumlFundingX96
            );
        } else {
            int256 equity = netMargin + netDelta.amount1();
            require(equity >= 0, Errors.NegativeEquity());
            closeTaker(s, msg.sender, p.posId, equity.toUint256());
            burn = true;
            emit IPerp.TakerClosed(p.posId, owner, p.marginDelta, sr, funding, util, netDelta, 0, 0);
        }
    }

    /// @dev Pays remaining equity and deletes the position and taker checkpoints.
    /// @param s The market storage to update.
    /// @param equityRecipient The recipient of the remaining position equity.
    /// @param posId The position ID.
    /// @param equity The position equity in USDC decimals.
    function closeTaker(PerpStorage storage s, address equityRecipient, uint256 posId, uint256 equity) internal {
        transferMargin(s, -equity.toInt128(), equityRecipient);
        delete s.positions[posId];
        delete s.takers[posId];
    }

    /*//////////////////////////////////////////////////////////////////////////
                               PERMISSIONLESS ACTIONS
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Transfers fresh USDC to repay bad debt first and credit the remainder to insurance.
    /// @param s The market storage to update.
    /// @param amount The amount in USDC decimals.
    function donate(PerpStorage storage s, uint128 amount) external {
        _checkTvlCap(s, amount);
        uint256 insuranceCredit = PerpAmmLogic.creditInsurance(s.solvencyState, amount);
        // creditInsurance returns the portion left after bad-debt repayment, so this subtraction is bounded.
        uint256 debtPayment = amount - insuranceCredit;
        s.feeFund.insurance += insuranceCredit.toUint80();
        // Unlike swap fees, donations are fresh collateral that is not already represented in totalMargin.
        // The portion replacing bad debt therefore becomes active collateral backing restored claims.
        s.solvencyState.totalMargin += debtPayment.toUint128();
        USDC.safeTransferFrom(msg.sender, address(this), amount);
        emit IPerp.Donated(msg.sender, amount, s.solvencyState.badDebt, s.feeFund.insurance);
    }

    /// @dev Accrues the elapsed interval and refreshes market prices, capacity, and rates.
    /// @param s The market storage to update.
    /// @param poolId The market's Uniswap V4 pool ID.
    function touch(PerpStorage storage s, PoolId poolId) external {
        Snapshot memory snap = accrue(s, poolId);
        refreshRatesAndEmas(s, poolId, snap.spots, snap.emas);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                      ACCRUAL
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Accrues funding and utilization at the previously cached rates and returns the current snapshot.
    /// @param s The market storage to update.
    /// @param poolId The market's Uniswap V4 pool ID.
    /// @return snap The current price and risk snapshot.
    function accrue(PerpStorage storage s, PoolId poolId) public returns (Snapshot memory snap) {
        return accrue(s, poolId, SafeBeaconIndex.read(s.modules.beacon, s.latency));
    }

    /// @dev Accrues funding and utilization at the previously cached rates and returns the current snapshot.
    /// @param s The market storage to update.
    /// @param poolId The market's Uniswap V4 pool ID.
    /// @param index The beacon index, scaled by 2^96.
    /// @return snap The current price and risk snapshot.
    function accrue(PerpStorage storage s, PoolId poolId, uint128 index) public returns (Snapshot memory snap) {
        Cumulatives memory cumls;
        (snap, cumls) = _previewAccrue(s, poolId, index);
        if (block.timestamp != s.rates.lastTouch) {
            uint256 longFeeX96 = cumls.longUtilPaymentsX96 - s.cumls.longUtilPaymentsX96;
            uint256 shortFeeX96 = cumls.shortUtilPaymentsX96 - s.cumls.shortUtilPaymentsX96;
            s.cumls = cumls;
            if (longFeeX96 != 0 || shortFeeX96 != 0) {
                PerpUtilizationLogic.accrue(s, poolId, longFeeX96, shortFeeX96);
            }
            emit IPerp.CumulativesAccrued(s.cumls);
        }
    }

    /// @dev View core of accrue: computes the snapshot and the cumulatives accrued to the current block in memory,
    /// without touching storage. accrue applies the result; previewPosition reads it to settle pending fees, so
    /// previews and write-path settlement share the same lazy-accrual math by construction.
    ///
    /// @param s The market storage to read.
    /// @param poolId The market's Uniswap V4 pool ID.
    /// @return snap The current price and risk snapshot.
    /// @return cumls The market cumulatives accrued to this block.
    function previewAccrue(PerpStorage storage s, PoolId poolId)
        internal
        view
        returns (Snapshot memory snap, Cumulatives memory cumls)
    {
        (snap, cumls) = _previewAccrue(s, poolId, SafeBeaconIndex.read(s.modules.beacon, s.latency));
    }

    /// @dev Conservative refresh for callers that do not supply an unchanged-pool guarantee.
    /// @param s The market storage to update.
    /// @param poolId The market's Uniswap V4 pool ID.
    /// @param newSpots The updated spot prices, scaled by 2^96.
    /// @param newEmas The updated EMAs, scaled by 2^96.
    function refreshRatesAndEmas(
        PerpStorage storage s,
        PoolId poolId,
        PricePair memory newSpots,
        PricePair memory newEmas
    ) public {
        refreshRatesAndEmas(s, poolId, newSpots, newEmas, _markPrice(s.modules.pricing, newSpots, newEmas), true);
    }

    /// @dev `markPrice` must be the pricing module's fair price for `newSpots` and `newEmas`. `poolMutated` is
    /// false only when this transaction has not changed pool liquidity or price since capacity was last cached.
    ///
    /// @param s The market storage to update.
    /// @param poolId The market's Uniswap V4 pool ID.
    /// @param newSpots The updated spot prices, scaled by 2^96.
    /// @param newEmas The updated EMAs, scaled by 2^96.
    /// @param markPrice The mark price, scaled by 2^96.
    /// @param poolMutated Whether pool price or liquidity changed since capacity was cached.
    function refreshRatesAndEmas(
        PerpStorage storage s,
        PoolId poolId,
        PricePair memory newSpots,
        PricePair memory newEmas,
        uint256 markPrice,
        bool poolMutated
    ) public {
        Rates memory newRates;

        newRates.lastTouch = uint40(block.timestamp);
        s.emas = newEmas;
        newRates.lastMark = markPrice;

        PerpUtilizationLogic.refresh(s, poolId, markPrice, newSpots, newEmas, poolMutated);

        // Utilization is intentionally floored to E6 precision before it reaches the fees module. The discarded
        // fraction is strictly less than one ppm, and positive utilization below one ppm is represented as zero.
        uint256 longUtil = _utilization(s.oi.long, s.cap.long);
        uint256 shortUtil = _utilization(s.oi.short, s.cap.short);

        (newRates.longUtilFeePerDay, newRates.shortUtilFeePerDay) = s.modules.fees.utilFees(longUtil, shortUtil);
        newRates.fundingPerDay = s.modules.funding.funding(newSpots, s.emas, newRates.lastMark);

        s.rates = newRates;
        emit IPerp.RatesAndEmasRefreshed(newRates, newSpots.index, s.emas);
    }

    /// @dev Returns floored E6 utilization, capped at 100%; zero capacity returns 100%.
    /// @param oi The side's taker open interest in perp atoms.
    /// @param capacity The closing capacity for the same side, in perp atoms.
    /// @return The floored utilization bucket, scaled by 1e6.
    function _utilization(uint128 oi, uint128 capacity) private pure returns (uint256) {
        return capacity == 0 ? E6 : uint256(oi).fullMulDiv(E6, capacity).min(E6);
    }

    /// @dev Applies exponential decay over the elapsed seconds to the previous price EMAs.
    /// @param prevEmas The previous EMAs, scaled by 2^96.
    /// @param spotObs The spot observations used for EMA decay, scaled by 2^96.
    /// @param emaWindow The EMA decay timescale in seconds.
    /// @param dt The elapsed time in seconds.
    /// @return currEmas The decayed AMM-price and index EMAs, scaled by 2^96.
    function _calcEmas(PricePair memory prevEmas, PricePair memory spotObs, uint256 emaWindow, uint256 dt)
        private
        pure
        returns (PricePair memory currEmas)
    {
        if (dt == 0) return prevEmas;

        uint256 alpha = (-dt.divWad(emaWindow).toInt256()).expWad().toUint256();
        currEmas.ammPrice = ((prevEmas.ammPrice * alpha + spotObs.ammPrice * (WAD - alpha)) / WAD).toUint128();
        currEmas.index = ((prevEmas.index * alpha + spotObs.index * (WAD - alpha)) / WAD).toUint128();
    }

    /// @dev Queries the trusted pricing module for the mark price.
    /// @param pricing The trusted pricing module.
    /// @param spots The AMM spot price and index, scaled by 2^96.
    /// @param emas The AMM-price and index EMAs, scaled by 2^96.
    /// @return The mark price, scaled by 2^96.
    function _markPrice(IPricing pricing, PricePair memory spots, PricePair memory emas)
        private
        view
        returns (uint256)
    {
        return pricing.fairPrice(spots.ammPrice, spots.index, emas.ammPrice, emas.index);
    }

    /// @dev Computes the current snapshot and lazy-accrued cumulatives without writing storage.
    /// @param s The market storage to read.
    /// @param poolId The market's Uniswap V4 pool ID.
    /// @param index The beacon index, scaled by 2^96.
    /// @return snap The current price and risk snapshot.
    /// @return cumls The market cumulatives accrued to this block.
    function _previewAccrue(PerpStorage storage s, PoolId poolId, uint128 index)
        private
        view
        returns (Snapshot memory snap, Cumulatives memory cumls)
    {
        (snap.tick, snap.sqrtAmmPrice, snap.spots.ammPrice) = PerpAmmLogic.poolState(poolId);
        snap.spots.index = index;

        uint256 dt = block.timestamp - s.rates.lastTouch;

        snap.emas = _calcEmas(s.emas, snap.spots, s.emaWindow, dt);
        snap.markPrice = _markPrice(s.modules.pricing, snap.spots, snap.emas);

        cumls = s.cumls;
        if (dt == 0) return (snap, cumls);

        Rates memory lastRates = s.rates;
        uint256 dtDays = dt.fullMulDiv(Q96, ONE_DAY);

        // Lazy accrual applies the previously cached rates to the full elapsed interval. Newly observed beacon/index
        // values affect EMAs, mark price, and the next cached funding rate, but do not split funding for this interval.
        int256 fundingAccrued = lastRates.fundingPerDay.sFullMulDiv(dtDays.toInt256(), WAD, false);
        FundingState memory fundingState = s.fundingState;
        PerpFundingLogic.accrue(fundingState, cumls, fundingAccrued, snap.sqrtAmmPrice);

        uint256 dtDaysMultMark = dtDays.fullMulDiv(lastRates.lastMark, Q96);
        uint256 longUtilFeesAccrued = lastRates.longUtilFeePerDay.mulWad(dtDaysMultMark);
        uint256 shortUtilFeesAccrued = lastRates.shortUtilFeePerDay.mulWad(dtDaysMultMark);

        cumls.longUtilPaymentsX96 += longUtilFeesAccrued;
        cumls.shortUtilPaymentsX96 += shortUtilFeesAccrued;

        (, uint256 longReserveX96) = PerpUtilizationLogic.split(longUtilFeesAccrued, s.oi.long, s.cap.long);
        (, uint256 shortReserveX96) = PerpUtilizationLogic.split(shortUtilFeesAccrued, s.oi.short, s.cap.short);
        cumls.longReserveUtilPaymentsX96 += longReserveX96;
        cumls.shortReserveUtilPaymentsX96 += shortReserveX96;
    }

    /*//////////////////////////////////////////////////////////////////////////
                                  LIQUIDATION FEES
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Caps the liquidation fee at the caller-supplied equity cap.
    /// @param nominalReward The nominal liquidation fee in USDC decimals.
    /// @param equityBeforeReward The equity available for the liquidation fee, in USDC decimals.
    /// @return paid The liquidation fee capped at nonnegative available equity.
    function capLiqFee(uint256 nominalReward, int256 equityBeforeReward) internal pure returns (uint256 paid) {
        if (equityBeforeReward <= 0) return 0;

        uint256 availableEquity = equityBeforeReward.toUint256();
        return nominalReward < availableEquity ? nominalReward : availableEquity;
    }

    /// @dev Nominal maker liquidation fee base for removing `liquidityAmount`: the maker value removed, excluding
    /// PnL lost solely because V4 floors each principal withdrawal. Inventory is taken at the mark clamped into the
    /// range, not at the live pool price. Settlement still uses real modifyLiquidity amounts; only the fee uses
    /// this hypothetical so a same-block pool push cannot inflate the reward.
    ///
    /// @param delta The signed perp and USD accounting balances.
    /// @param sqrtPriceL The range's lower square root price, scaled by 2^96.
    /// @param sqrtPriceU The range's upper square root price, scaled by 2^96.
    /// @param liquidity The liquidity used for the calculation.
    /// @param liquidityAmount The maker liquidity to liquidate.
    /// @param markP The mark price, scaled by 2^96.
    /// @return feeBase The maker value used for the nominal liquidation fee, in USDC decimals.
    function makerMarkLiqFeeBase(
        Delta delta,
        uint160 sqrtPriceL,
        uint160 sqrtPriceU,
        uint128 liquidity,
        uint128 liquidityAmount,
        uint256 markP
    ) internal pure returns (uint256 feeBase) {
        uint160 sqrtMark = uint160(markP.mulSqrt(Q96).clamp(sqrtPriceL, sqrtPriceU));
        (uint256 valBefore, int256 pnlBefore) = valPnl(delta, sqrtMark, sqrtPriceL, sqrtPriceU, liquidity, markP);
        (uint256 perps, uint256 usd) =
            LiquidityAmounts.getAmountsForLiquidity(sqrtMark, sqrtPriceL, sqrtPriceU, liquidityAmount);
        Delta afterDelta = delta + toBalanceDelta(perps.toInt128(), usd.toInt128());
        uint128 liqAfter = liquidity - liquidityAmount;
        (uint256 valAfter, int256 pnlAfter) = liqAfter == 0
            ? valPnl(afterDelta, markP)
            : valPnl(afterDelta, sqrtMark, sqrtPriceL, sqrtPriceU, liqAfter, markP);
        feeBase = valBefore.zeroFloorSub(valAfter);
        if (pnlBefore > pnlAfter) feeBase = feeBase.zeroFloorSub((pnlBefore - pnlAfter).toUint256());
    }

    /*//////////////////////////////////////////////////////////////////////////
                                   HEALTH CHECKS
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Cash-backed equity for initial-margin admission: settled margin plus only the negative part of the
    /// unrealized PnL. Unrealized profit — mark-versus-execution basis included — is never initial-margin
    /// collateral, so admission is path independent: it depends only on the resulting position, never on how many
    /// calls built it. Liquidation, backstop, and repair gates keep using full economic equity (margin + PnL).
    ///
    /// @param settledMargin The settled margin in USDC decimals.
    /// @param pnl The unrealized PnL in USDC decimals.
    /// @return Settled margin plus negative unrealized PnL, in USDC decimals.
    function admissionEquity(int256 settledMargin, int256 pnl) internal pure returns (int256) {
        return pnl < 0 ? settledMargin + pnl : settledMargin;
    }

    /// @dev Tests the floored E6 equity-to-value ratio against the reference; nonpositive equity scores zero.
    /// @param equity The position equity in USDC decimals.
    /// @param posVal The position value at mark, in USDC decimals.
    /// @param refMr The reference margin ratio, scaled by 1e6.
    /// @return Whether equity meets the reference margin ratio.
    function isHealthy(int256 equity, uint256 posVal, uint24 refMr) internal pure returns (bool) {
        return (equity <= 0 ? 0 : equity.toUint256().fullMulDiv(E6, posVal == 0 ? 1 : posVal)) >= refMr;
    }

    /// @dev Requires cash-backed equity to meet initial margin, or accepts an eligible repair with no worse signed
    /// health.
    ///
    /// Notes:
    /// - Cash-backed admission counts unrealized losses but excludes unrealized gains.
    /// - The repair path requires no new exposure and no margin withdrawal; comparisons use the same frozen mark.
    ///
    /// @param initMr The live initial margin ratio, scaled by 1e6.
    /// @param repairEligible Whether the action creates no new exposure and withdraws no margin.
    /// @param preEquity The settled pre-action equity in USDC decimals.
    /// @param preVal The pre-action position value in USDC decimals.
    /// @param postMargin The settled post-action margin in USDC decimals.
    /// @param postPnl The post-action unrealized PnL in USDC decimals.
    /// @param postVal The post-action position value in USDC decimals.
    function checkActionHealth(
        uint24 initMr,
        bool repairEligible,
        int256 preEquity,
        uint256 preVal,
        int256 postMargin,
        int256 postPnl,
        uint256 postVal
    ) internal pure {
        require(
            isHealthy(admissionEquity(postMargin, postPnl), postVal, initMr)
                || (repairEligible && _healthNotWorse(preEquity, preVal, postMargin + postPnl, postVal)),
            Errors.MarginRatioTooLow()
        );
    }

    /// @dev Checks the maximum buy cost or minimum sell proceeds against the swap USD delta.
    /// @param delta The signed perp and USD accounting balances.
    /// @param amt1Limit The maximum USD paid on a buy or minimum USD received on a sell.
    function _checkTakerAmountLimits(Delta delta, uint256 amt1Limit) private pure {
        if (delta.amount0() > 0) {
            require(delta.amount1().abs() <= amt1Limit, Errors.MaxAmtExceeded());
            return;
        }
        if (delta.amount0() < 0) require(delta.amount1().abs() >= amt1Limit, Errors.MinAmtUnmet());
    }

    /// @dev Whether a voluntary taker adjustment creates new exposure: opening from flat, flipping side, or
    /// increasing the absolute perp balance. A side flip always counts, even when the new balance is smaller,
    /// because it is a new position on the opposite side.
    ///
    /// @param oldPerpBalance The signed perp balance before the action.
    /// @param newPerpBalance The signed perp balance after the action.
    /// @return Whether the action opens, flips, or increases absolute exposure.
    function _createsNewExposure(int256 oldPerpBalance, int256 newPerpBalance) private pure returns (bool) {
        if (newPerpBalance == 0) return false;
        if (oldPerpBalance == 0 || (oldPerpBalance < 0) != (newPerpBalance < 0)) return true;
        return newPerpBalance.abs() > oldPerpBalance.abs();
    }

    /// @dev Quote moved from a taker's delta into its margin so admission cannot net a loss against a favourable
    /// fill versus the mark. Equity, liquidation, and close payouts are unchanged; only the margin / quote split
    /// moves.
    /// - Flip: the closed position's quote plus its close hop, the realized close PnL, gain or loss. Only the open
    /// hop's quote stays in the delta, so a flip needs what close-then-open needs.
    /// - Partial reduce: the loss the closed slice locks in below its average cost (lockedInLoss).
    /// - Increase: when the existing leg and the fill disagree in sign at the mark, the losing side's PnL: the
    /// existing loss when the fill beats the mark, the fill's mark loss when the existing leg is in profit. This
    /// resets that side's basis to the mark, and a later mark move does not reverse it, so admission can stay
    /// stricter than a fresh position's until a full close. It is never looser, and reductions and deposits still
    /// pass through the repair branch on real equity.
    ///
    /// @param oldDelta The position balances before the swap.
    /// @param netDelta The position balances after the swap.
    /// @param closeQuote The USD balance exchanged by the closing leg of a flip.
    /// @param swapDelta The balances exchanged by the adjustment swap.
    /// @param oldPnl The pre-action unrealized PnL in USDC decimals.
    /// @param markP The mark price, scaled by 2^96.
    /// @param margin The available position margin in USDC decimals.
    /// @return The signed quote amount to add to margin and subtract from the quote balance.
    function _foldedQuote(
        Delta oldDelta,
        Delta netDelta,
        int256 closeQuote,
        Delta swapDelta,
        int256 oldPnl,
        uint256 markP,
        int256 margin
    ) private pure returns (int256) {
        int128 oldPerp = oldDelta.amount0();
        int128 newPerp = netDelta.amount0();
        if (oldPerp == 0 || newPerp == 0) return 0;
        if ((oldPerp < 0) != (newPerp < 0)) return int256(oldDelta.amount1()) + closeQuote;
        if (newPerp.abs() < oldPerp.abs()) return lockedInLoss(oldDelta, netDelta, margin);
        if (newPerp.abs() == oldPerp.abs()) return 0;
        (, int256 fillPnl) = valPnl(swapDelta, markP);
        if (oldPnl < 0 && fillPnl > 0) return oldPnl;
        if (oldPnl > 0 && fillPnl < 0) return fillPnl;
        return 0;
    }

    /// @dev Loss a partial reduce locks in: the quote it realized below the closed slice's average cost, rounded
    /// against the position. Folding it into margin keeps the rest of the position's paper gain from cancelling it.
    /// Capped at `margin` so an underwater position can still reduce; the part above margin stays in the quote leg,
    /// where the kept slice's paper gain can net it. A loss hidden that way needs the entry between the pool and
    /// the mark, so per unit it is below the pool-to-mark gap, and a pool stranded outside the price-impact band
    /// cannot be reduced away from the mark. With the band below the taker liquidation ratio, as deployed, the cap
    /// therefore binds only on a position that is already liquidatable.
    ///
    /// @param oldDelta The position balances before the swap.
    /// @param netDelta The position balances after the swap.
    /// @param margin The available position margin in USDC decimals.
    /// @return loss The nonpositive quote amount folded into margin, in USDC decimals.
    function lockedInLoss(Delta oldDelta, Delta netDelta, int256 margin) internal pure returns (int256 loss) {
        int256 keptQuote =
            int256(oldDelta.amount1()).sFullMulDiv(netDelta.amount0().abs().toInt256(), oldDelta.amount0().abs(), true);
        loss = netDelta.amount1() - keptQuote;
        if (loss >= 0 || margin <= 0) return 0;
        if (loss < -margin) loss = -margin;
    }

    /// @dev Combines two swap results and retains the second swap's final AMM price.
    /// @param a The first swap result.
    /// @param b The second swap result.
    /// @return The combined balances, fees, and final price.
    function _addSwapResults(SwapResult memory a, SwapResult memory b) private pure returns (SwapResult memory) {
        b.delta = a.delta + b.delta;
        b.totalFeeAmt += a.totalFeeAmt;
        b.lpFeeAmt += a.lpFeeAmt;
        b.protocolFeeAmt += a.protocolFeeAmt;
        b.creatorFeeAmt += a.creatorFeeAmt;
        b.insuranceFeeAmt += a.insuranceFeeAmt;
        b.feeFundFeeAmt += a.feeFundFeeAmt;
        return b;
    }

    /// @dev Exact signed comparison equityAfter / valAfter >= equityBefore / valBefore, cross-multiplied through
    /// fullMulDiv's 512-bit intermediate: flooring the quotient is harmless against an integer threshold (floor(a *
    /// b / d) >= c if a * b >= c * d), so E6 rounding cannot mask a health decrease, and non-positive equity keeps
    /// its ordering instead of being floored to zero. A zero value falls back to 1 — the same convention as
    /// isHealthy and healthImproved, defining a valueless position's health as its bare equity — so a zero
    /// denominator cannot vacuously satisfy the comparison. fullMulDiv reverts if the quotient itself exceeds
    /// uint256, which requires magnitudes far beyond any real market; that failure is a revert, never a wrong
    /// comparison.
    ///
    /// @param equityBefore The pre-action equity in USDC decimals.
    /// @param valBefore The pre-action position value in USDC decimals.
    /// @param equityAfter The post-action equity in USDC decimals.
    /// @param valAfter The post-action position value in USDC decimals.
    /// @return Whether post-action health is at least pre-action health.
    function _healthNotWorse(int256 equityBefore, uint256 valBefore, int256 equityAfter, uint256 valAfter)
        private
        pure
        returns (bool)
    {
        if (valBefore == 0) valBefore = 1;
        if (valAfter == 0) valAfter = 1;
        if (equityBefore < 0 && equityAfter >= 0) return true;
        if (equityAfter < 0 && equityBefore >= 0) return false;
        if (equityAfter >= 0) {
            // both non-negative: equityAfter * valBefore >= equityBefore * valAfter
            return equityAfter.toUint256().fullMulDiv(valBefore, valAfter) >= equityBefore.toUint256();
        }
        // both negative: -|after| / valAfter >= -|before| / valBefore <=> |before| * valAfter >= |after| * valBefore
        return equityBefore.abs().fullMulDiv(valAfter, valBefore) >= equityAfter.abs();
    }

    /*//////////////////////////////////////////////////////////////////////////
                                      CAPACITY
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Calculates a range's above-price inventory and below-price room at X64 precision.
    ///
    /// Notes:
    /// - `longX64` maps to physical short-close depth; `shortX64` maps to physical long-close depth.
    ///
    /// @param sqrtAmmPrice The AMM square root price, scaled by 2^96.
    /// @param sqrtPriceLower The range's lower square root price, scaled by 2^96.
    /// @param sqrtPriceUpper The range's upper square root price, scaled by 2^96.
    /// @param liquidity The liquidity used for the calculation.
    /// @return longX64 The above-price perp inventory, scaled by 2^64.
    /// @return shortX64 The below-price perp room, scaled by 2^64.
    function calcCapacityX64(uint160 sqrtAmmPrice, uint160 sqrtPriceLower, uint160 sqrtPriceUpper, uint128 liquidity)
        internal
        pure
        returns (uint256 longX64, uint256 shortX64)
    {
        if (sqrtAmmPrice <= sqrtPriceLower) {
            longX64 = PerpAmmLogic.getAmount0X64(sqrtPriceLower, sqrtPriceUpper, liquidity);
        } else if (sqrtAmmPrice < sqrtPriceUpper) {
            longX64 = PerpAmmLogic.getAmount0X64(sqrtAmmPrice, sqrtPriceUpper, liquidity);
            shortX64 = PerpAmmLogic.getAmount0X64(sqrtPriceLower, sqrtAmmPrice, liquidity);
        } else {
            shortX64 = PerpAmmLogic.getAmount0X64(sqrtPriceLower, sqrtPriceUpper, liquidity);
        }
    }

    /*//////////////////////////////////////////////////////////////////////////
                             OPEN INTEREST AND SOLVENCY
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Updates taker open interest, enforces physical coverage, and refreshes cached rates.
    /// @param s The market storage to update.
    /// @param poolId The market's Uniswap V4 pool ID.
    /// @param snap The action's frozen price and risk snapshot.
    /// @param oldPerpDelta The signed perp balance before the action.
    /// @param newPerpDelta The signed perp balance after the action.
    /// @param sr The swap balances, fees, and final AMM price.
    /// @param poolMutated Whether pool price or liquidity changed since capacity was cached.
    function _applyTakerSwapState(
        PerpStorage storage s,
        PoolId poolId,
        Snapshot memory snap,
        int128 oldPerpDelta,
        int128 newPerpDelta,
        SwapResult memory sr,
        bool poolMutated
    ) private {
        updateOpenInterest(s, oldPerpDelta, newPerpDelta);
        PricePair memory newSpots = PricePair({ammPrice: uint128(sr.ammPrice), index: snap.spots.index});
        // A swap can move the AMM price, which a pricing module may fold into the mark. A zero swap leaves
        // the snapshot mark valid.
        if (poolMutated) refreshRatesAndEmas(s, poolId, newSpots, snap.emas);
        else refreshRatesAndEmas(s, poolId, newSpots, snap.emas, snap.markPrice, false);
        emit IPerp.OpenInterestUpdated(s.oi);
    }

    /// @dev Realizes reserve-directed utilization fees against bad debt and insurance.
    /// @param s The market storage to update.
    /// @param posId The position ID.
    /// @param perpDelta The signed perp amount; positive is long and negative is short.
    /// @param taker The side-specific utilization checkpoints.
    /// @return insuranceCredit The portion credited to insurance after repaying bad debt.
    function realizeReserve(PerpStorage storage s, uint256 posId, Taker memory taker, int128 perpDelta)
        internal
        returns (uint256 insuranceCredit)
    {
        uint256 amount = PerpUtilizationLogic.reserveAccrued(s.cumls, taker, perpDelta);
        if (amount == 0) return 0;
        insuranceCredit = PerpAmmLogic.creditInsurance(s.solvencyState, amount);
        s.feeFund.insurance += insuranceCredit.toUint80();
        emit IPerp.UtilizationReserveRealized(posId, amount, amount - insuranceCredit, insuranceCredit);
    }

    /// @dev Finalize after rescue deposits or terminal loss coverage, before any payout.
    /// @param s The market storage to update.
    /// @param insuranceCredit The reserve amount finalized as insurance, in USDC decimals.
    function removeReserveFromMargin(PerpStorage storage s, uint256 insuranceCredit) internal {
        if (insuranceCredit == 0) return;
        s.solvencyState.totalMargin -= insuranceCredit.toUint128();
        emit IPerp.UtilizationReserveRemovedFromMargin(insuranceCredit, s.solvencyState.totalMargin);
    }

    /// @dev Removes finalized fee-fund claims from total margin; debt-repayment portions remain backing collateral.
    /// @param s The market storage to update.
    /// @param sr The swap balances, fees, and final AMM price.
    function removeSwapFeesFromMargin(PerpStorage storage s, SwapResult memory sr) internal {
        // Only fees that became live fee-fund claims leave the margin-backing pool; the portion
        // that repaid bad debt stays in the system. Checked so an accounting gap reverts
        // instead of wrapping totalMargin, which is the loss-socialization denominator.
        uint256 feeAmt = sr.feeFundFeeAmt;
        if (feeAmt == 0) return;
        s.solvencyState.totalMargin -= feeAmt.toUint128();
        // Together with MarginTransferred, the last totalMargin-bearing event of a transaction is
        // the final total.
        emit IPerp.SwapFeesRemovedFromMargin(feeAmt, s.solvencyState.totalMargin);
    }

    /// @dev Updates both sides of taker open interest and enforces physical closing capacity.
    /// @param s The market storage to update.
    /// @param oldPerpDelta The signed perp balance before the action.
    /// @param newPerpDelta The signed perp balance after the action.
    function updateOpenInterest(PerpStorage storage s, int128 oldPerpDelta, int128 newPerpDelta) internal {
        OpenInterest memory openInterest = _nextOpenInterest(s.oi, oldPerpDelta, newPerpDelta);

        checkPhysicalCapacity(openInterest, s.physicalCap);
        s.oi = openInterest;
    }

    /// @dev Removes the old exposure and adds the new exposure to an in-memory open-interest ledger.
    /// @param oi The in-memory long and short open interest to update.
    /// @param oldPerpDelta The signed perp balance before the action.
    /// @param newPerpDelta The signed perp balance after the action.
    /// @return The updated open-interest ledger.
    function _nextOpenInterest(OpenInterest memory oi, int256 oldPerpDelta, int256 newPerpDelta)
        private
        pure
        returns (OpenInterest memory)
    {
        if (oldPerpDelta > 0) oi.long -= oldPerpDelta.abs().toUint128();
        else if (oldPerpDelta < 0) oi.short -= oldPerpDelta.abs().toUint128();

        if (newPerpDelta > 0) oi.long += newPerpDelta.abs().toUint128();
        else if (newPerpDelta < 0) oi.short += newPerpDelta.abs().toUint128();
        return oi;
    }

    /*//////////////////////////////////////////////////////////////////////////
                                 VALUATION AND FEES
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Calculates pending maker funding from raw perp exposure, range inventory, and funding correction.
    /// @param s The market storage to read.
    /// @param pos The position balances and funding checkpoint.
    /// @param maker The maker range and settlement checkpoints.
    /// @param makerFunding The current range-dependent funding cumulatives.
    /// @param sqrtPriceL The range's lower square root price, scaled by 2^96.
    /// @param sqrtPriceU The range's upper square root price, scaled by 2^96.
    /// @return funding The signed funding payment; positive amounts are owed by the position.
    function makerFundingAccrued(
        PerpStorage storage s,
        Position memory pos,
        Maker memory maker,
        MakerFunding memory makerFunding,
        uint160 sqrtPriceL,
        uint160 sqrtPriceU
    ) internal view returns (int256 funding) {
        return makerFundingAccrued(s.cumls, pos, maker, makerFunding, sqrtPriceL, sqrtPriceU);
    }

    /// @dev Memory-cumulatives variant shared with previewPosition, which settles against cumulatives accrued in
    /// memory by previewAccrue rather than storage.
    ///
    /// @param cumls The market cumulatives used for settlement.
    /// @param pos The position balances and funding checkpoint.
    /// @param maker The maker range and settlement checkpoints.
    /// @param makerFunding The current range-dependent funding cumulatives.
    /// @param sqrtPriceL The range's lower square root price, scaled by 2^96.
    /// @param sqrtPriceU The range's upper square root price, scaled by 2^96.
    /// @return funding The signed funding payment; positive amounts are owed by the position.
    function makerFundingAccrued(
        Cumulatives memory cumls,
        Position memory pos,
        Maker memory maker,
        MakerFunding memory makerFunding,
        uint160 sqrtPriceL,
        uint160 sqrtPriceU
    ) internal pure returns (int256 funding) {
        int256 baseFunding = int256(pos.delta.amount0())
            .sFullMulDiv(cumls.fundingX96 - pos.lastCumlFundingX96, Q96, true);

        int256 perpAmtBelowX96 = maker.liquidity.toInt256()
            * (PerpFundingLogic.inverseSqrtPriceX96(sqrtPriceL) - PerpFundingLogic.inverseSqrtPriceX96(sqrtPriceU));
        int256 fundingBelow =
            perpAmtBelowX96.sFullMulDiv(makerFunding.belowX96 - maker.lastCumlFunding.belowX96, Q192, true);

        int256 fundingWithin = maker.liquidity.toInt256()
            .sFullMulDiv(makerFunding.withinInventoryX192 - maker.lastCumlFunding.withinInventoryX192, Q192, true);
        int256 fundingCorrection = maker.liquidity.toInt256()
            .sFullMulDiv(cumls.fundingCorrectionX128 - maker.lastFundingCorrectionX128, Q128, true);

        funding = baseFunding + fundingBelow + fundingWithin + fundingCorrection;
    }

    /// @dev Calculates maker swap and utilization earnings, rounding down and allowing fee-growth wraparound.
    /// @param maker The maker range and settlement checkpoints.
    /// @param lpFeeGrowthInsideX128 The current fee growth inside the maker range, scaled by 2^128.
    /// @return The combined LP and utilization earnings in USDC decimals.
    function makerLpFeesAccrued(Maker memory maker, uint256 lpFeeGrowthInsideX128) internal pure returns (uint256) {
        // LP fee growth wraps by design, as in Uniswap; only deltas are meaningful.
        unchecked {
            return (lpFeeGrowthInsideX128 - maker.lastLpFeeGrowthInsideX128).fullMulDiv(maker.liquidity, Q128);
        }
    }

    /// @dev Calculates signed funding and upward-rounded utilization payments since the position checkpoints.
    /// @param s The market storage to read.
    /// @param pos The position balances and funding checkpoint.
    /// @param taker The side-specific utilization checkpoints.
    /// @return total The signed total funding and utilization payment in USDC decimals.
    /// @return funding The signed funding payment; positive amounts are owed by the position.
    /// @return util The taker utilization payment in USDC decimals.
    function takerFeesAccrued(PerpStorage storage s, Taker memory taker, Position memory pos)
        internal
        view
        returns (int256 total, int256 funding, uint256 util)
    {
        return takerFeesAccrued(s.cumls, taker, pos);
    }

    /// @dev Memory-cumulatives variant shared with previewPosition (see makerFundingAccrued).
    /// @param cumls The market cumulatives used for settlement.
    /// @param pos The position balances and funding checkpoint.
    /// @param taker The side-specific utilization checkpoints.
    /// @return total The signed total funding and utilization payment in USDC decimals.
    /// @return funding The signed funding payment; positive amounts are owed by the position.
    /// @return util The taker utilization payment in USDC decimals.
    function takerFeesAccrued(Cumulatives memory cumls, Taker memory taker, Position memory pos)
        internal
        pure
        returns (int256 total, int256 funding, uint256 util)
    {
        int256 perpDelta = pos.delta.amount0();
        funding = perpDelta.sFullMulDiv(cumls.fundingX96 - pos.lastCumlFundingX96, Q96, true);
        if (perpDelta > 0) {
            util = perpDelta.abs().fullMulDivUp(cumls.longUtilPaymentsX96 - taker.lastUtilPaymentsX96, Q96);
        } else if (perpDelta < 0) {
            util = perpDelta.abs().fullMulDivUp(cumls.shortUtilPaymentsX96 - taker.lastUtilPaymentsX96, Q96);
        }

        total = funding + util.toInt256();
    }

    /// @dev Maker posVal is the larger of the range's inventory and its perp debt, both at mark. Sold perps sit in
    /// the inventory as USD and are never added on top. The debt is the short left once the range has sold all its
    /// perps, so no pool move raises it and an add raises it by the perps deposited. A long residual adds to the
    /// inventory.
    ///
    /// @param delta The signed perp and USD accounting balances.
    /// @param sqrtAmmP The AMM square root price, scaled by 2^96.
    /// @param sqrtPriceL The range's lower square root price, scaled by 2^96.
    /// @param sqrtPriceU The range's upper square root price, scaled by 2^96.
    /// @param liq The maker liquidity.
    /// @param markP The mark price, scaled by 2^96.
    /// @return posVal The position value at mark, in USDC decimals.
    /// @return unrealizedPnl The unrealized PnL at mark, in USDC decimals.
    function valPnl(Delta delta, uint160 sqrtAmmP, uint160 sqrtPriceL, uint160 sqrtPriceU, uint128 liq, uint256 markP)
        internal
        pure
        returns (uint256 posVal, int256 unrealizedPnl)
    {
        (uint256 perps, uint256 usd) = LiquidityAmounts.getAmountsForLiquidity(sqrtAmmP, sqrtPriceL, sqrtPriceU, liq);

        uint256 liquidityVal = perps.fullMulDivN(markP, Q96_RES) + usd;
        int256 residualVal = delta.amount0().sFullMulDiv(markP.toInt256(), Q96, false) + delta.amount1();
        uint256 perpVal = delta.amount0().abs().fullMulDiv(markP, Q96);
        if (delta.amount0() < 0) posVal = liquidityVal > perpVal ? liquidityVal : perpVal;
        else posVal = liquidityVal + perpVal;
        unrealizedPnl = liquidityVal.toInt256() + residualVal;
    }

    /// @dev Calculates position value and unrealized PnL at the supplied mark price.
    /// @param delta The signed perp and USD accounting balances.
    /// @param markP The mark price, scaled by 2^96.
    /// @return posVal The position value at mark, in USDC decimals.
    /// @return unrealizedPnl The unrealized PnL at mark, in USDC decimals.
    function valPnl(Delta delta, uint256 markP) internal pure returns (uint256 posVal, int256 unrealizedPnl) {
        int256 perpVal = delta.amount0().sFullMulDiv(markP.toInt256(), Q96, false);
        posVal = perpVal.abs();
        unrealizedPnl = perpVal + delta.amount1();
    }

    /*//////////////////////////////////////////////////////////////////////////
                                       TICKS
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Calculates fee growth inside a range from global and per-tick outside growth.
    /// @param s The market storage to read.
    /// @param lowerTick The maker range's lower tick.
    /// @param upperTick The maker range's upper tick.
    /// @param currentTick The pool's current tick.
    /// @return feeGrowthInsideX128 The fee growth inside the range, scaled by 2^128.
    function lpFeeGrowthInside(PerpStorage storage s, int24 lowerTick, int24 upperTick, int24 currentTick)
        internal
        view
        returns (uint256 feeGrowthInsideX128)
    {
        uint256 feeGrowthGlobalX128 = s.cumls.lpFeeGrowthGlobalX128;
        uint256 lowerFeeGrowthOutsideX128 = s.ticks[lowerTick].lpFeeGrowthOutsideX128;
        uint256 upperFeeGrowthOutsideX128 = s.ticks[upperTick].lpFeeGrowthOutsideX128;

        // LP fee growth wraps by design, as in Uniswap; only deltas are meaningful. The inside value can underflow
        // even without a global wrap, because a tick's outside value depends on when it was initialized.
        unchecked {
            uint256 feeGrowthBelowX128 =
                currentTick >= lowerTick ? lowerFeeGrowthOutsideX128 : feeGrowthGlobalX128 - lowerFeeGrowthOutsideX128;
            uint256 feeGrowthAboveX128 =
                currentTick < upperTick ? upperFeeGrowthOutsideX128 : feeGrowthGlobalX128 - upperFeeGrowthOutsideX128;

            feeGrowthInsideX128 = feeGrowthGlobalX128 - feeGrowthBelowX128 - feeGrowthAboveX128;
        }
    }

    /*//////////////////////////////////////////////////////////////////////////
                                      FUNDING
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Reconstructs below-range and within-range funding from tick checkpoints.
    /// @param s The market storage to read.
    /// @param lowerTick The maker range's lower tick.
    /// @param upperTick The maker range's upper tick.
    /// @param currentTick The pool's current tick.
    /// @param sqrtPriceU The range's upper square root price, scaled by 2^96.
    /// @return makerFunding The current maker range-funding cumulatives.
    function makerCumlFunding(
        PerpStorage storage s,
        int24 lowerTick,
        int24 upperTick,
        int24 currentTick,
        uint160 sqrtPriceU
    ) internal view returns (MakerFunding memory makerFunding) {
        return makerCumlFunding(s, s.cumls, lowerTick, upperTick, currentTick, sqrtPriceU);
    }

    /// @dev Memory-cumulatives variant shared with previewPosition (see makerFundingAccrued). Tick checkpoints are
    /// unaffected by lazy accrual, so they are always read from storage. sqrtPriceU is the range's upper sqrt
    /// price.
    ///
    /// @param s The market storage to read.
    /// @param cumls The market cumulatives used for settlement.
    /// @param lowerTick The maker range's lower tick.
    /// @param upperTick The maker range's upper tick.
    /// @param currentTick The pool's current tick.
    /// @param sqrtPriceU The range's upper square root price, scaled by 2^96.
    /// @return makerFunding The current maker range-funding cumulatives.
    function makerCumlFunding(
        PerpStorage storage s,
        Cumulatives memory cumls,
        int24 lowerTick,
        int24 upperTick,
        int24 currentTick,
        uint160 sqrtPriceU
    ) internal view returns (MakerFunding memory makerFunding) {
        TickInfo storage tickLower = s.ticks[lowerTick];
        TickInfo storage tickUpper = s.ticks[upperTick];

        int256 cumlFundingDivSqrtPBelowLowerX192;
        int256 cumlFundingBelowUpperX96;
        int256 cumlFundingDivSqrtPBelowUpperX192;

        if (currentTick >= lowerTick) {
            makerFunding.belowX96 = tickLower.cumlFundingOppX96;
            cumlFundingDivSqrtPBelowLowerX192 = tickLower.cumlFundingDivSqrtPOppX192;
        } else {
            makerFunding.belowX96 = cumls.fundingX96 - tickLower.cumlFundingOppX96;
            cumlFundingDivSqrtPBelowLowerX192 = cumls.fundingDivSqrtPX192 - tickLower.cumlFundingDivSqrtPOppX192;
        }

        if (currentTick >= upperTick) {
            cumlFundingBelowUpperX96 = tickUpper.cumlFundingOppX96;
            cumlFundingDivSqrtPBelowUpperX192 = tickUpper.cumlFundingDivSqrtPOppX192;
        } else {
            cumlFundingBelowUpperX96 = cumls.fundingX96 - tickUpper.cumlFundingOppX96;
            cumlFundingDivSqrtPBelowUpperX192 = cumls.fundingDivSqrtPX192 - tickUpper.cumlFundingDivSqrtPOppX192;
        }

        int256 withinX96 = cumlFundingBelowUpperX96 - makerFunding.belowX96;
        int256 divSqrtPriceWithinX192 = cumlFundingDivSqrtPBelowUpperX192 - cumlFundingDivSqrtPBelowLowerX192;
        // An exact integer product: checked arithmetic reverts instead of wrapping. Its magnitude is bounded by the
        // funding accumulator's total variation times 1/sqrt(MIN_SQRT_PRICE_X96), the same class as
        // cumls.fundingDivSqrtPX192, which already has to fit int256.
        makerFunding.withinInventoryX192 =
            divSqrtPriceWithinX192 - withinX96 * PerpFundingLogic.inverseSqrtPriceX96(sqrtPriceU);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                  SNAPSHOT HELPERS
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Checkpoints the utilization cumulatives of the side perpDelta holds: the perp balance the position is
    /// stored with, which is never zero because a flat taker is deleted rather than stored.
    ///
    /// @param s The market storage to read.
    /// @param perpDelta The signed perp amount; positive is long and negative is short.
    /// @return The current side-specific utilization checkpoints.
    function currentTaker(PerpStorage storage s, int128 perpDelta) internal view returns (Taker memory) {
        return perpDelta > 0
            ? Taker({
                lastUtilPaymentsX96: s.cumls.longUtilPaymentsX96,
                lastReserveUtilPaymentsX96: s.cumls.longReserveUtilPaymentsX96
            })
            : Taker({
                lastUtilPaymentsX96: s.cumls.shortUtilPaymentsX96,
                lastReserveUtilPaymentsX96: s.cumls.shortReserveUtilPaymentsX96
            });
    }

    /*//////////////////////////////////////////////////////////////////////////
                                  CAPACITY LEDGER
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Applies a maker liquidity change to the physical ledger and enforces close coverage on the result.
    /// longX64/shortX64 are the calcCapacityX64 components at the current AMM price — for removals too, never a
    /// stored add-time value — and map crosswise: perp above the price (longX64) backs short closes, room below it
    /// (shortX64) backs long closes.
    ///
    /// Removals clamp at zero instead of using checked subtraction: pool-favoring sqrt-price rounding lets a live
    /// re-evaluation exceed the rotation-tracked ledger by sub-atom dust, and a strict subtraction would let that
    /// dust block final removals. Clamping under-reports, the conservative direction. With no maker liquidity left,
    /// both directions are zero regardless of any positive rotation residue. This also prevents a subsequent maker
    /// conversion from admitting unbacked taker open interest.
    ///
    /// @param s The market storage to update.
    /// @param longX64 The above-price perp contribution, scaled by 2^64; maps to short-close depth.
    /// @param shortX64 The below-price perp contribution, scaled by 2^64; maps to long-close depth.
    /// @param add Whether to add, rather than remove, the capacity contribution.
    function updatePhysicalCapacity(PerpStorage storage s, uint256 longX64, uint256 shortX64, bool add) internal {
        PhysicalCapacity memory phys = s.physicalCap;
        if (add) {
            phys.longCloseX64 += shortX64;
            phys.shortCloseX64 += longX64;
        } else if (s.fundingState.makerLiquidity == 0) {
            phys = PhysicalCapacity(0, 0);
        } else {
            phys.longCloseX64 -= shortX64.min(phys.longCloseX64);
            phys.shortCloseX64 -= longX64.min(phys.shortCloseX64);
        }
        s.physicalCap = phys;

        checkPhysicalCapacity(s.oi, phys);
        emit IPerp.PhysicalCapacityUpdated(phys);
    }

    /// @dev Each side's open interest must stay within the perp the pool can physically execute in its closing
    /// direction. Checked on both sides after every pool mutation and OI change, because an action on one side can
    /// consume the depth the other needs to close.
    ///
    /// @param oi The taker open interest to evaluate.
    /// @param phys The physical closing-capacity ledger.
    function checkPhysicalCapacity(OpenInterest memory oi, PhysicalCapacity memory phys) internal pure {
        require(oi.long <= phys.longCloseX64 >> 64, Errors.LongCloseCapacityExceeded());
        require(oi.short <= phys.shortCloseX64 >> 64, Errors.ShortCloseCapacityExceeded());
    }

    /*//////////////////////////////////////////////////////////////////////////
                                 MARGIN AND PAYOUTS
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Routes an external payout through the market's withdrawal controller when one is configured: instant
    /// payouts wire straight to the recipient after consuming bucket capacity, and payouts that do not fit are
    /// escrowed in full in the controller behind the market's challenge window. Escrowed funds have already left
    /// totalMargin, so the position action itself never reverts for capacity reasons.
    ///
    /// @param withdrawalController The payout controller; zero sends payouts directly.
    /// @param to The USDC recipient.
    /// @param payout The USDC amount to release.
    function releasePayout(address withdrawalController, address to, uint256 payout) internal {
        if (payout == 0) return;
        if (
            withdrawalController == address(0)
                || IWithdrawalController(withdrawalController).requestPayout(to, payout.toUint128())
        ) USDC.safeTransfer(to, payout);
        else USDC.safeTransfer(withdrawalController, payout);
    }

    /// @dev Transfers unaccounted USDC directly without changing the books.
    /// @param s The market storage to update.
    /// @param recipient The USDC recipient.
    /// @return amount The unaccounted USDC transferred to the recipient.
    function claimSurplus(PerpStorage storage s, address recipient) internal returns (uint256 amount) {
        require(recipient != address(0), Errors.ZeroAddress());
        FeeFund memory fees = s.feeFund;
        uint256 accounted = uint256(s.solvencyState.totalMargin) + uint256(fees.insurance) + uint256(fees.creatorFees)
            + uint256(fees.protocolFees);
        uint256 balance = USDC.balanceOf(address(this));
        require(balance > accounted, Errors.NoSurplus());
        amount = balance - accounted;
        USDC.safeTransfer(recipient, amount);
        emit IPerp.SurplusRecovered(recipient, amount);
    }

    /// @dev Transfers a signed margin amount and updates active collateral, applying any outgoing bad-debt haircut.
    /// @param s The market storage to update.
    /// @param marginDelta The USDC margin change; positive deposits and negative withdraws.
    /// @param to The USDC recipient.
    function transferMargin(PerpStorage storage s, int128 marginDelta, address to) internal {
        if (marginDelta > 0) {
            _checkTvlCap(s, marginDelta.abs());
            USDC.safeTransferFrom(msg.sender, address(this), marginDelta.abs());
            s.solvencyState.totalMargin += uint128(marginDelta);
        } else if (marginDelta < 0) {
            // Payouts are socialized while bad debt exists: the recipient gets the post-haircut
            // amount and the haircut extinguishes bad debt. Only the USDC that actually left the
            // pool exits totalMargin; the retained haircut still backs claims counted there.
            uint256 payout = PerpAmmLogic.socializeLoss(s.solvencyState, marginDelta.abs());
            s.solvencyState.totalMargin -= payout.toUint128();
            releasePayout(s.withdrawalController, to, payout);
        }
        emit IPerp.MarginTransferred(marginDelta, s.solvencyState.totalMargin);
    }

    /// @dev Rejects fresh USDC ingress above the accounted-TVL cap.
    ///
    /// Notes:
    /// - Accounted TVL is active collateral plus insurance, creator fees, and protocol fees.
    /// - Escrowed claims have already exited the market and are excluded.
    ///
    /// @param s The market storage to read.
    /// @param amount The incoming USDC amount.
    function _checkTvlCap(PerpStorage storage s, uint256 amount) private view {
        FeeFund memory feeFund = s.feeFund;
        uint256 accountedTvl = uint256(s.solvencyState.totalMargin) + uint256(feeFund.insurance)
            + uint256(feeFund.creatorFees) + uint256(feeFund.protocolFees);
        require(accountedTvl + amount <= s.tvlCap, Errors.TvlCapExceeded());
    }
}
