// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {BalanceDelta as Delta, toBalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {LiquidityAmounts as LiqAmts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {FixedPointMathLib} from "solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "solady/src/utils/SafeCastLib.sol";

import {IPerp} from "../interfaces/IPerp.sol";
import {E6, MAX_PROTOCOL_FEE, Q96} from "./Constants.sol";
import {Errors} from "./Errors.sol";
import {PerpAmmLogic} from "./PerpAmmLogic.sol";
import {PerpFundingLogic} from "./PerpFundingLogic.sol";
import {PerpLogic} from "./PerpLogic.sol";
import {PerpMakerLogic} from "./PerpMakerLogic.sol";
import {SignedFixedPointMathLib} from "./SignedFixedPointMathLib.sol";
import {Maker, MakerFunding, PerpStorage, Position, PricePair, Snapshot, SwapResult, Taker} from "./Structs.sol";

/// @title PerpLiquidationLogic
/// @notice Liquidates and backstops maker and taker positions.
library PerpLiquidationLogic {
    using FixedPointMathLib for *;
    using SafeCastLib for *;
    using SignedFixedPointMathLib for *;

    /*//////////////////////////////////////////////////////////////////////////
                                       MAKER
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Liquidates maker liquidity, reserving the residual taker buffer before paying a liquidation fee.
    /// @param s The market storage to update.
    /// @param poolId The market's Uniswap V4 pool ID.
    /// @param posId The position ID.
    /// @param owner The recorded position owner and payout authority.
    /// @param liquidationFeeRecipient The recipient of the paid liquidation fee.
    /// @param liquidityAmount The maker liquidity to liquidate.
    /// @return burn Whether the caller must clear the position owner.
    function liquidateMaker(
        PerpStorage storage s,
        PoolId poolId,
        uint256 posId,
        address owner,
        address liquidationFeeRecipient,
        uint128 liquidityAmount
    ) external returns (bool burn) {
        Position memory pos = s.positions[posId];
        Maker memory maker = s.makers[posId];
        uint128 oldLiquidity = maker.liquidity;
        require(liquidityAmount != 0, Errors.ZeroLiquidity());
        require(liquidityAmount <= oldLiquidity, Errors.MaxAmtExceeded());

        Snapshot memory snap = PerpLogic.accrue(s, poolId);

        uint160 sqrtPl = TickMath.getSqrtPriceAtTick(maker.tickLower);
        uint160 sqrtPu = TickMath.getSqrtPriceAtTick(maker.tickUpper);

        (uint256 valBefore, int256 pnlBefore) =
            PerpLogic.valPnl(pos.delta, snap.sqrtAmmPrice, sqrtPl, sqrtPu, maker.liquidity, snap.markPrice);
        // Fee base is mark-clamped inventory for this removal size; live valPnl stays for equity and the health
        // denominator so a pool push cannot inflate the nominal fee.
        uint256 markFeeBase =
            PerpLogic.makerMarkLiqFeeBase(pos.delta, sqrtPl, sqrtPu, oldLiquidity, liquidityAmount, snap.markPrice);
        MakerFunding memory makerFunding =
            PerpLogic.makerCumlFunding(s, maker.tickLower, maker.tickUpper, snap.tick, sqrtPu);
        int256 funding = PerpLogic.makerFundingAccrued(s, pos, maker, makerFunding, sqrtPl, sqrtPu);
        uint256 lpFeeGrowthInsideX128 = PerpLogic.lpFeeGrowthInside(s, maker.tickLower, maker.tickUpper, snap.tick);
        uint256 lpFees = PerpLogic.makerLpFeesAccrued(maker, lpFeeGrowthInsideX128);

        Delta delta = PerpAmmLogic.modifyLiquidity(posId, maker.tickLower, maker.tickUpper, -liquidityAmount.toInt128());

        int256 marginBeforeLiqFee = pos.margin.toInt256() + lpFees.toInt256() - funding;
        pos.delta = pos.delta + delta;
        pos.lastCumlFundingX96 = s.cumls.fundingX96;
        PerpFundingLogic.changeLiquidity(
            s.fundingState, snap.sqrtAmmPrice, sqrtPl, sqrtPu, -liquidityAmount.toInt128(), delta.amount0()
        );

        // A liquidation may not strand outstanding OI: if the removal breaks close coverage it reverts,
        // leaving the position backstoppable in place.
        (uint256 longX64, uint256 shortX64) =
            PerpLogic.calcCapacityX64(snap.sqrtAmmPrice, sqrtPl, sqrtPu, liquidityAmount);
        PerpLogic.updatePhysicalCapacity(s, longX64, shortX64, false);

        maker.liquidity = oldLiquidity - liquidityAmount;
        maker.lastCumlFunding = makerFunding;
        maker.lastFundingCorrectionX128 = s.cumls.fundingCorrectionX128;
        maker.lastLpFeeGrowthInsideX128 = lpFeeGrowthInsideX128;

        // The residual a full removal would leave, marked as a taker (both legs); partial removals at this price
        // leave it unchanged.
        (uint256 perps, uint256 usd) =
            LiqAmts.getAmountsForLiquidity(snap.sqrtAmmPrice, sqrtPl, sqrtPu, maker.liquidity);
        (uint256 residualVal, int256 residualPnl) =
            PerpLogic.valPnl(pos.delta + toBalanceDelta(perps.toInt128(), usd.toInt128()), snap.markPrice);
        uint256 valAfter;
        int256 pnlAfter;
        if (maker.liquidity != 0) {
            (valAfter, pnlAfter) =
                PerpLogic.valPnl(pos.delta, snap.sqrtAmmPrice, sqrtPl, sqrtPu, maker.liquidity, snap.markPrice);
        } else {
            PerpMakerLogic.deleteTicks(s, poolId, maker.tickLower, maker.tickUpper);
            (valAfter, pnlAfter) = (residualVal, residualPnl);
        }

        int256 liqFeeAmt = markFeeBase.fullMulDiv(s.modules.fees.liqFee(), E6).toInt256();
        int256 equityBefore = marginBeforeLiqFee + pnlBefore;
        (, uint24 liqMr,) = s.modules.marginRatios.makerMarginRatios();
        require(!PerpLogic.isHealthy(equityBefore - liqFeeAmt, valBefore, liqMr), Errors.NotLiquidatable());

        // Cap the fee at the full-removal equity less the residual's taker liquidation buffer (rounded up).
        (, uint24 takerLiqMr,) = s.modules.marginRatios.takerMarginRatios();
        int256 feeCapEquity = marginBeforeLiqFee + residualPnl - residualVal.fullMulDivUp(takerLiqMr, E6).toInt256();
        liqFeeAmt = PerpLogic.capLiqFee(liqFeeAmt.toUint256(), feeCapEquity).toInt256();
        int256 netMargin = marginBeforeLiqFee - liqFeeAmt;

        if (maker.liquidity != 0) {
            require(netMargin >= 0, Errors.NegativeMargin());
            pos.margin = netMargin.toUint256().toUint128();
            require(healthImproved(equityBefore, valBefore, netMargin + pnlAfter, valAfter), Errors.HealthNotImproved());
            s.positions[posId] = pos;
            s.makers[posId] = maker;
            PerpLogic.refreshRatesAndEmas(s, poolId, snap.spots, snap.emas);
            emit IPerp.MakerAdjusted(
                posId,
                owner,
                0,
                0,
                funding,
                lpFees,
                pos.delta,
                pos.margin,
                maker.liquidity,
                pos.lastCumlFundingX96,
                maker.lastCumlFunding
            );
        } else if (pos.delta.amount0() != 0) {
            // The quote leg stays in the taker delta. No bad debt is recognized here: cash-only
            // equity ignores the perp leg's value, so booking it would socialize debt the perp
            // leg may cover (and forgive quote debt the owner could later reclaim by closing).
            // Negative cash after the capped fee folds into the quote leg so margin stays
            // unsigned; a totally insolvent conversion is immediately liquidatable, and
            // liquidateTaker's full close realizes the perp leg and settles true equity through
            // accountBadDebt.
            if (netMargin < 0) {
                pos.delta = toBalanceDelta(pos.delta.amount0(), (pos.delta.amount1() + netMargin).toInt128());
                pos.margin = 0;
            } else {
                pos.margin = netMargin.toUint256().toUint128();
            }
            s.positions[posId] = pos;
            s.takers[posId] = PerpLogic.currentTaker(s, pos.delta.amount0());
            PerpLogic.updateOpenInterest(s, 0, pos.delta.amount0());
            PerpLogic.refreshRatesAndEmas(s, poolId, snap.spots, snap.emas);
            emit IPerp.OpenInterestUpdated(s.oi);
            emit IPerp.MakerConverted(
                posId,
                owner,
                0,
                0,
                funding,
                lpFees,
                pos.delta,
                pos.margin,
                0,
                pos.lastCumlFundingX96,
                MakerFunding(0, 0)
            );
        } else {
            uint256 remainingEquity = accountBadDebt(s, netMargin + pos.delta.amount1());
            pos.margin = remainingEquity.toUint128();
            PerpLogic.transferMargin(s, -pos.margin.toInt128(), owner);
            burn = true;
            PerpLogic.refreshRatesAndEmas(s, poolId, snap.spots, snap.emas);
            emit IPerp.MakerClosed(posId, owner, 0, 0, funding, lpFees, pos.delta, 0, 0, 0, MakerFunding(0, 0));
            delete s.positions[posId];
        }
        if (maker.liquidity == 0) delete s.makers[posId];

        emit IPerp.MakerLiquidated(posId, liquidationFeeRecipient, liquidityAmount, liqFeeAmt.toUint256());
        // Outgoing margin transfer: existing insolvency socialization can still haircut the fee.
        PerpLogic.transferMargin(s, -liqFeeAmt.toInt128(), liquidationFeeRecipient);
    }

    /// @dev The post-backstop gate requires full equity to satisfy the liquidation margin ratio, while liquidation
    /// eligibility subtracts the prospective liquidation fee from equity first. A backstop near the accepted
    /// minimum can therefore leave the received position immediately liquidatable in the next transaction.
    /// Backstoppers who intend to keep the position should size marginIn to clear the liquidation margin ratio plus
    /// the full-size liquidation fee (or restore to the initial margin ratio); the gate here is a floor, not a
    /// safety guarantee.
    ///
    /// @param s The market storage to update.
    /// @param poolId The market's Uniswap V4 pool ID.
    /// @param posId The position ID.
    /// @param marginIn The USDC margin supplied by the backstopper.
    /// @param posRecipient The position owner after the backstop.
    function backstopMaker(PerpStorage storage s, PoolId poolId, uint256 posId, uint128 marginIn, address posRecipient)
        external
    {
        Position memory pos = s.positions[posId];
        Maker memory maker = s.makers[posId];

        Snapshot memory snap = PerpLogic.accrue(s, poolId);

        uint160 sqrtPl = TickMath.getSqrtPriceAtTick(maker.tickLower);
        uint160 sqrtPu = TickMath.getSqrtPriceAtTick(maker.tickUpper);

        MakerFunding memory makerFunding =
            PerpLogic.makerCumlFunding(s, maker.tickLower, maker.tickUpper, snap.tick, sqrtPu);
        int256 funding = PerpLogic.makerFundingAccrued(s, pos, maker, makerFunding, sqrtPl, sqrtPu);
        uint256 lpFeeGrowthInsideX128 = PerpLogic.lpFeeGrowthInside(s, maker.tickLower, maker.tickUpper, snap.tick);
        uint256 lpFees = PerpLogic.makerLpFeesAccrued(maker, lpFeeGrowthInsideX128);

        int256 marginBefore = pos.margin.toInt256() + lpFees.toInt256() - funding;
        pos.margin = (marginBefore + marginIn.toInt256()).toUint256().toUint128();
        pos.lastCumlFundingX96 = s.cumls.fundingX96;

        maker.lastCumlFunding = makerFunding;
        maker.lastFundingCorrectionX128 = s.cumls.fundingCorrectionX128;
        maker.lastLpFeeGrowthInsideX128 = lpFeeGrowthInsideX128;

        (uint256 val, int256 pnl) =
            PerpLogic.valPnl(pos.delta, snap.sqrtAmmPrice, sqrtPl, sqrtPu, maker.liquidity, snap.markPrice);

        (, uint24 liqMr, uint24 backstopMr) = s.modules.marginRatios.makerMarginRatios();
        require(!PerpLogic.isHealthy(marginBefore + pnl, val, backstopMr), Errors.NotLiquidatable());
        require(PerpLogic.isHealthy(pos.margin.toInt256() + pnl, val, liqMr), Errors.MarginRatioTooLow());

        s.positions[posId] = pos;
        s.makers[posId] = maker;

        PerpLogic.refreshRatesAndEmas(s, poolId, snap.spots, snap.emas);
        PerpLogic.transferMargin(s, marginIn.toInt128(), address(this));
        emit IPerp.MakerBackstopped(
            posId,
            marginIn,
            posRecipient,
            funding,
            lpFees,
            pos.margin,
            pos.delta,
            maker.liquidity,
            pos.lastCumlFundingX96,
            maker.lastCumlFunding
        );
    }

    /*//////////////////////////////////////////////////////////////////////////
                                       TAKER
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Eligibility deliberately subtracts only the deterministic liquidation fee from equity. The forced close
    /// additionally charges swap fees on the closed volume and realizes slippage — both from position margin — so
    /// recognition lags a fee-inclusive measure by up to the total swap-fee rate times value, and the realized
    /// equity is lower than the gate implies. Slippage is unknowable at gate time, so the gate cannot be exact; the
    /// liquidation margin ratio is the buffer that must absorb all closing costs (see IMarginRatios). The paid fee
    /// is min(nominal, max(post-slice equity − worst-case remainder close, 0)). The close is the adverse edge of
    /// the price-impact band, and the fee rate is the module maximum plus the protocol-fee cap. A full close has no
    /// remainder, so the reserve is zero. Partial `healthImproved` scores the equity-capped nominal fee. A reserve
    /// that zeros the payout does not waive the freeze when post-slice equity still covers that fee. Negative
    /// equity scores a zero fee, so an underwater partial that improves the loss ratio can still reduce exposure.
    ///
    /// @param s The market storage to update.
    /// @param poolId The market's Uniswap V4 pool ID.
    /// @param posId The position ID.
    /// @param owner The recorded position owner and payout authority.
    /// @param liquidationFeeRecipient The recipient of the paid liquidation fee.
    /// @param perpAmount The absolute perp amount to liquidate.
    /// @return burn Whether the caller must clear the position owner.
    function liquidateTaker(
        PerpStorage storage s,
        PoolId poolId,
        uint256 posId,
        address owner,
        address liquidationFeeRecipient,
        uint128 perpAmount
    ) external returns (bool burn) {
        Position memory pos = s.positions[posId];
        Taker memory taker = s.takers[posId];
        int128 oldPerpDelta = pos.delta.amount0();
        uint128 fullPerpAmount = oldPerpDelta.abs().toUint128();
        require(perpAmount != 0, Errors.ZeroDelta());
        require(perpAmount <= fullPerpAmount, Errors.MaxAmtExceeded());

        Snapshot memory snap = PerpLogic.accrue(s, poolId);

        (uint256 valBefore, int256 pnlBefore) = PerpLogic.valPnl(pos.delta, snap.markPrice);
        (int256 accruedFees, int256 funding, uint256 util) = PerpLogic.takerFeesAccrued(s, taker, pos);
        int256 settledMargin = pos.margin.toInt256() - accruedFees;
        int256 liqFeeAmt =
            uint256(perpAmount).fullMulDiv(snap.markPrice, Q96).fullMulDiv(s.modules.fees.liqFee(), E6).toInt256();
        int256 equityBefore = settledMargin + pnlBefore;
        (, uint24 liqMr,) = s.modules.marginRatios.takerMarginRatios();
        require(!PerpLogic.isHealthy(equityBefore - liqFeeAmt, valBefore, liqMr), Errors.NotLiquidatable());

        int256 perpDelta = oldPerpDelta > 0 ? -perpAmount.toInt256() : perpAmount.toInt256();
        bool terminal = perpAmount == fullPerpAmount;
        SwapResult memory sr = PerpAmmLogic.swap(s, poolId, perpDelta, snap, terminal);

        Delta netDelta = pos.delta + sr.delta;
        PerpFundingLogic.changeBase(s.fundingState, sr.delta.amount0());

        PerpLogic.updateOpenInterest(s, oldPerpDelta, terminal ? int128(0) : netDelta.amount0());
        PerpLogic.refreshRatesAndEmas(
            s, poolId, PricePair({ammPrice: uint128(sr.ammPrice), index: snap.spots.index}), snap.emas
        );
        emit IPerp.OpenInterestUpdated(s.oi);
        int256 marginAfterClose = settledMargin - sr.totalFeeAmt;
        uint256 reserveCredit = PerpLogic.realizeReserve(s, posId, taker, oldPerpDelta);

        (uint256 valAfter, int256 pnlAfter) = PerpLogic.valPnl(netDelta, snap.markPrice);
        int256 equityAfterSlice = marginAfterClose + pnlAfter;
        uint256 nominalFee = liqFeeAmt.toUint256();
        // Equity cap only. The close reserve below reduces the payout, not this score.
        int256 healthEquityAfter = equityAfterSlice - PerpLogic.capLiqFee(nominalFee, equityAfterSlice).toInt256();
        uint256 reserve;
        if (netDelta.amount0() != 0) {
            (uint256 sqrtMin, uint256 sqrtMax) = s.modules.priceImpact
                .sqrtPriceBounds(
                    snap.spots.ammPrice, snap.spots.index, snap.emas.ammPrice, snap.emas.index, snap.markPrice
                );
            reserve = takerCloseReserve(
                netDelta.amount0(), valAfter, sqrtMin, sqrtMax, s.modules.fees.maxSwapFee() + MAX_PROTOCOL_FEE
            );
        }
        liqFeeAmt = PerpLogic.capLiqFee(nominalFee, equityAfterSlice - reserve.toInt256()).toInt256();
        int256 netMargin = marginAfterClose - liqFeeAmt;

        if (!terminal) {
            // Earlier folds lower stored margin, so this can revert where the unfolded split would not. A full
            // liquidation settles on equity and is unaffected.
            require(netMargin >= 0, Errors.NegativeMargin());
            // As for a voluntary partial reduce, the slice's locked-in loss moves into margin. Equity is unchanged.
            int256 lockedLoss = PerpLogic.lockedInLoss(pos.delta, netDelta, netMargin);
            pos.delta = toBalanceDelta(netDelta.amount0(), (netDelta.amount1() - lockedLoss).toInt128());
            pos.margin = (netMargin + lockedLoss).toUint256().toUint128();
            if (lockedLoss != 0) emit IPerp.QuoteFolded(posId, lockedLoss);
            pos.lastCumlFundingX96 = s.cumls.fundingX96;
            require(healthImproved(equityBefore, valBefore, healthEquityAfter, valAfter), Errors.HealthNotImproved());
            s.positions[posId] = pos;
            s.takers[posId] = PerpLogic.currentTaker(s, pos.delta.amount0());
            PerpLogic.removeSwapFeesFromMargin(s, sr);
            PerpLogic.removeReserveFromMargin(s, reserveCredit);
            emit IPerp.TakerAdjusted(posId, owner, 0, sr, funding, util, pos.delta, pos.margin, pos.lastCumlFundingX96);
        } else {
            // The written-off perp remainder no longer belongs to an active position.
            PerpFundingLogic.changeBase(s.fundingState, -netDelta.amount0());
            // pnlAfter charges any written-off remainder at mark.
            uint256 remainingEquity = accountBadDebt(s, netMargin + pnlAfter);
            PerpLogic.removeSwapFeesFromMargin(s, sr);
            PerpLogic.removeReserveFromMargin(s, reserveCredit);
            PerpLogic.closeTaker(s, owner, posId, remainingEquity);
            burn = true;
            emit IPerp.TakerClosed(posId, owner, 0, sr, funding, util, netDelta, 0, 0);
        }

        emit IPerp.TakerLiquidated(posId, liquidationFeeRecipient, perpAmount, liqFeeAmt.toUint256());

        // Outgoing margin transfer: existing insolvency socialization can still haircut the fee.
        PerpLogic.transferMargin(s, -liqFeeAmt.toInt128(), liquidationFeeRecipient);
    }

    /// @dev Equity a later close of the remainder can consume at the adverse edge of the band. Shorts buy at
    /// `sqrtMax`; longs sell at `sqrtMin`. The fee is `maxSwapFeeE6`, clamped to 100%, on that quote. A favorable
    /// edge floors at zero. The quote rounds against the position (up for shorts, down for longs) and the fee
    /// rounds up, so a fill inside the band can exceed the reserve only by the per-segment rounding of the swap's
    /// own fees.
    ///
    /// @param amount0 The signed perp exposure of the remaining taker position.
    /// @param valAtMark The remaining position value at mark, in USDC decimals.
    /// @param sqrtMin The lower execution square root price, scaled by 2^96.
    /// @param sqrtMax The upper execution square root price, scaled by 2^96.
    /// @param maxSwapFeeE6 The maximum aggregate swap-fee rate, including protocol fees, scaled by 1e6.
    /// @return The worst-case cost of closing the remainder, in USDC decimals.
    function takerCloseReserve(
        int128 amount0,
        uint256 valAtMark,
        uint256 sqrtMin,
        uint256 sqrtMax,
        uint256 maxSwapFeeE6
    ) internal pure returns (uint256) {
        bool long = amount0 > 0;
        uint256 sqrtEdge = long ? sqrtMin : sqrtMax;
        uint256 edgePriceX96 = long ? sqrtEdge.fullMulDiv(sqrtEdge, Q96) : sqrtEdge.fullMulDivUp(sqrtEdge, Q96);
        uint256 quote = long
            ? uint256(amount0.abs()).fullMulDiv(edgePriceX96, Q96)
            : uint256(amount0.abs()).fullMulDivUp(edgePriceX96, Q96);
        uint256 fee = quote.fullMulDivUp(maxSwapFeeE6.min(uint256(E6)), E6);
        int256 edgeLoss = long ? valAtMark.toInt256() - quote.toInt256() : quote.toInt256() - valAtMark.toInt256();
        return (edgeLoss + fee.toInt256()).max(int256(0)).toUint256();
    }

    /// @dev The post-backstop gate requires full equity to satisfy the liquidation margin ratio, while liquidation
    /// eligibility subtracts the prospective liquidation fee from equity first. A backstop near the accepted
    /// minimum can therefore leave the received position immediately liquidatable in the next transaction.
    /// Backstoppers who intend to keep the position should size marginIn to clear the liquidation margin ratio plus
    /// the full-size liquidation fee (or restore to the initial margin ratio); the gate here is a floor, not a
    /// safety guarantee.
    ///
    /// @param s The market storage to update.
    /// @param poolId The market's Uniswap V4 pool ID.
    /// @param posId The position ID.
    /// @param marginIn The USDC margin supplied by the backstopper.
    /// @param posRecipient The position owner after the backstop.
    function backstopTaker(PerpStorage storage s, PoolId poolId, uint256 posId, uint128 marginIn, address posRecipient)
        external
    {
        Position memory pos = s.positions[posId];
        Taker memory taker = s.takers[posId];

        Snapshot memory snap = PerpLogic.accrue(s, poolId);

        (int256 accruedFees, int256 funding, uint256 util) = PerpLogic.takerFeesAccrued(s, taker, pos);
        int256 netMargin = pos.margin.toInt256() - accruedFees;
        pos.lastCumlFundingX96 = s.cumls.fundingX96;

        (uint256 val, int256 pnl) = PerpLogic.valPnl(pos.delta, snap.markPrice);

        (, uint24 liqMr, uint24 backstopMr) = s.modules.marginRatios.takerMarginRatios();
        require(!PerpLogic.isHealthy(netMargin + pnl, val, backstopMr), Errors.NotLiquidatable());
        pos.margin = (netMargin + marginIn.toInt256()).toUint256().toUint128();
        require(PerpLogic.isHealthy(pos.margin.toInt256() + pnl, val, liqMr), Errors.MarginRatioTooLow());

        PerpLogic.transferMargin(s, marginIn.toInt128(), address(this));
        uint256 reserveCredit = PerpLogic.realizeReserve(s, posId, taker, pos.delta.amount0());
        PerpLogic.removeReserveFromMargin(s, reserveCredit);
        s.positions[posId] = pos;
        s.takers[posId] = PerpLogic.currentTaker(s, pos.delta.amount0());

        PerpLogic.refreshRatesAndEmas(s, poolId, snap.spots, snap.emas);
        emit IPerp.TakerBackstopped(
            posId, marginIn, posRecipient, funding, util, pos.delta, pos.margin, pos.lastCumlFundingX96
        );
    }

    /*//////////////////////////////////////////////////////////////////////////
                                HEALTH AND BAD DEBT
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Partial-liq improvement is an exact signed equity/value ratio, not a 1e6-bucket compare.
    /// @param equityBefore The pre-action equity in USDC decimals.
    /// @param valBefore The pre-action position value in USDC decimals.
    /// @param equityAfter The post-action equity in USDC decimals.
    /// @param valAfter The post-action position value in USDC decimals.
    /// @return Whether the remaining position's signed equity-to-value ratio improved.
    function healthImproved(int256 equityBefore, uint256 valBefore, int256 equityAfter, uint256 valAfter)
        internal
        pure
        returns (bool)
    {
        if (equityBefore < 0 && equityAfter >= 0) return true;
        if (equityBefore >= 0 && equityAfter < 0) return false;

        uint256 afterDen = valAfter == 0 ? 1 : valAfter;
        uint256 beforeDen = valBefore == 0 ? 1 : valBefore;
        uint256 afterMag = equityAfter.abs();
        uint256 beforeMag = equityBefore.abs();

        return equityAfter >= 0
            ? afterMag.fullMulGt(beforeDen, beforeMag, afterDen)
            : beforeMag.fullMulGt(afterDen, afterMag, beforeDen);
    }

    /// @dev Consumes insurance against negative equity and records any uncovered loss as bad debt.
    /// @param s The market storage to update.
    /// @param equity The position equity in USDC decimals.
    /// @return remainingEquity The nonnegative equity remaining after any bad-debt accounting.
    function accountBadDebt(PerpStorage storage s, int256 equity) internal returns (uint256 remainingEquity) {
        if (equity >= 0) return equity.toUint256();
        remainingEquity = 0;

        uint256 badDebt = equity.abs();
        uint256 insurance = s.feeFund.insurance;
        uint256 covered = badDebt > insurance ? insurance : badDebt;
        if (covered != 0) {
            // Consumed insurance becomes active collateral backing the winning claim created by the loss.
            s.feeFund.insurance = (insurance - covered).toUint80();
            s.solvencyState.totalMargin += covered.toUint128();
        }
        if (badDebt <= insurance) {
            // fully insured losses still consume insurance, so event-only monitors need this
            emit IPerp.BadDebtAccounted(badDebt, badDebt, s.feeFund.insurance, s.solvencyState.badDebt);
            return 0;
        }

        // `badDebt > insurance` is guaranteed by the early return above, so this cannot underflow.
        uint256 uncovered = badDebt - insurance;
        // Accumulate with checked arithmetic so the running total can never silently wrap a uint128:
        // `toUint128()` caps a single event and the checked `+=` caps the cumulative total. A revert at the
        // uint128 ceiling is strictly safer than a wrap, which would under-haircut later withdrawals.
        s.solvencyState.badDebt += uncovered.toUint128();
        emit IPerp.BadDebtAccounted(badDebt, insurance, 0, s.solvencyState.badDebt);
    }
}
