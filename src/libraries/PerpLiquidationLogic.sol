// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import "./Errors.sol";
import "./Events.sol";
import "./Constants.sol";
import "./Structs.sol";
import {PerpLogic} from "./PerpLogic.sol";
import {PerpAmmLogic} from "./PerpAmmLogic.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SignedFixedPointMathLib} from "./SignedFixedPointMathLib.sol";
import {BalanceDelta as Delta, toBalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";

/// @dev Liquidation and backstop logic, split into its own linked library so it does not contribute to
/// PerpLogic's deployed code size. Function bodies are moved verbatim from PerpLogic and reuse PerpLogic's
/// internal helpers (inlined here), so liquidation paths and the rest of the write paths share the same
/// math by construction. Calls to PerpLogic.accrue (public) delegatecall into the PerpLogic library.
library PerpLiquidationLogic {
    using FixedPointMathLib for *;
    using SignedFixedPointMathLib for *;
    using SafeCastLib for *;

    function liquidateMaker(
        PerpStorage storage s,
        Env memory env,
        uint256 posId,
        address owner,
        address liquidationFeeRecipient,
        uint128 liquidityAmount
    ) external returns (bool burn) {
        Position memory pos = s.positions[posId];
        Maker memory maker = s.makers[posId];
        uint128 oldLiquidity = maker.liquidity;
        if (liquidityAmount == 0) revert ZeroLiquidity();
        if (liquidityAmount > oldLiquidity) revert MaxAmtExceeded();

        Snapshot memory snap = PerpLogic.accrue(s, env);

        uint160 sqrtPl = TickMath.getSqrtPriceAtTick(maker.tickLower);
        uint160 sqrtPu = TickMath.getSqrtPriceAtTick(maker.tickUpper);

        (uint256 valBefore, int256 pnlBefore) =
            PerpLogic.valPnl(pos.delta, snap.sqrtAmmPrice, sqrtPl, sqrtPu, maker.liquidity, snap.markPrice);
        MakerFunding memory makerFunding = PerpLogic.makerCumlFunding(s, maker.tickLower, maker.tickUpper, snap.tick);
        MakerTimeFees memory timeFees = PerpLogic.makerFeesAccrued(s, pos, maker, makerFunding, sqrtPl, sqrtPu);
        uint256 lpFeeGrowthInsideX128 = PerpLogic.lpFeeGrowthInside(s, maker.tickLower, maker.tickUpper, snap.tick);
        uint256 lpFees = PerpLogic.makerLpFeesAccrued(maker, lpFeeGrowthInsideX128);

        Delta delta = PerpLogic.modifyLiq(posId, maker.tickLower, maker.tickUpper, -liquidityAmount.toInt128());

        int256 marginBeforeLiqFee;
        unchecked {
            marginBeforeLiqFee = pos.margin.toInt256() + lpFees.toInt256() - timeFees.total;
        }
        pos.delta = pos.delta + delta;
        pos.lastCumlFundingX96 = s.cumls.fundingX96;

        PerpLogic.updateCapacity(s, PerpLogic.prorateCapacityX64(maker, liquidityAmount, oldLiquidity), false);

        int256 liqFeeAmt =
            valBefore.fullMulDiv(liquidityAmount, oldLiquidity).fullMulDiv(env.modules.fees.liqFee(), E6).toInt256();
        int256 equityBefore;
        unchecked {
            equityBefore = marginBeforeLiqFee + pnlBefore;
        }
        if (PerpLogic.isHealthy(equityBefore - liqFeeAmt, valBefore, pos.liqMarginRatio)) revert NotLiquidatable();
        int256 netMargin;
        unchecked {
            netMargin = marginBeforeLiqFee - liqFeeAmt;
        }

        unchecked {
            maker.liquidity = oldLiquidity - liquidityAmount;
        }
        maker.lastCumlFunding = makerFunding;
        maker.lastLpFeeGrowthInsideX128 = lpFeeGrowthInsideX128;
        maker.lastLongUtilEarningsX96 = s.cumls.longUtilEarningsX96;
        maker.lastShortUtilEarningsX96 = s.cumls.shortUtilEarningsX96;

        if (maker.liquidity != 0) {
            if (netMargin < 0) revert NegativeMargin();
            pos.margin = netMargin.toUint256().toUint128();
            (uint256 valAfter, int256 pnlAfter) =
                PerpLogic.valPnl(pos.delta, snap.sqrtAmmPrice, sqrtPl, sqrtPu, maker.liquidity, snap.markPrice);
            if (!PerpLogic.healthImproved(equityBefore, valBefore, netMargin + pnlAfter, valAfter)) {
                revert HealthNotImproved();
            }
            s.positions[posId] = pos;
            s.makers[posId] = maker;
            emit MakerAdjusted(posId, owner, 0, 0, timeFees.funding, timeFees.longUtil, timeFees.shortUtil, lpFees);
            emit MakerLiquidated(posId, liquidityAmount, liqFeeAmt.toUint256());
        } else {
            PerpLogic.deleteTicks(s, env.poolId, maker.tickLower, maker.tickUpper);

            if (pos.delta.amount0() != 0) {
                // The quote leg stays in the taker delta. No bad debt is recognized here: cash-only
                // equity ignores the perp leg's value, so booking it would socialize debt the perp
                // leg may cover (and forgive quote debt the owner could later reclaim by closing).
                // Any fee shortfall folds into the quote leg so margin stays unsigned; a totally
                // insolvent conversion is immediately liquidatable, and liquidateTaker's full close
                // realizes the perp leg and settles true equity through accountBadDebt.
                if (netMargin < 0) {
                    pos.delta = toBalanceDelta(pos.delta.amount0(), (pos.delta.amount1() + netMargin).toInt128());
                    pos.margin = 0;
                } else {
                    pos.margin = netMargin.toUint256().toUint128();
                }
                (pos.initMarginRatio, pos.liqMarginRatio, pos.backstopMarginRatio) =
                    env.modules.marginRatios.takerMarginRatios();
                s.positions[posId] = pos;
                Taker memory taker = PerpLogic.currentTaker(s);
                s.takers[posId] = taker;
                PerpLogic.updateOpenInterest(s, 0, pos.delta.amount0());
                emit MakerConverted(posId, owner, 0, 0, timeFees.funding, timeFees.longUtil, timeFees.shortUtil, lpFees);
                emit MakerLiquidated(posId, liquidityAmount, liqFeeAmt.toUint256());
            } else {
                int256 equity;
                unchecked {
                    equity = netMargin + pos.delta.amount1();
                }
                uint256 remainingEquity = PerpLogic.accountBadDebt(s, equity);
                pos.margin = remainingEquity.toUint128();
                PerpLogic.transferMargin(s, env, -pos.margin.toInt128(), owner);
                burn = true;
                emit MakerClosed(posId, owner, 0, 0, timeFees.funding, timeFees.longUtil, timeFees.shortUtil, lpFees);
                emit MakerLiquidated(posId, liquidityAmount, liqFeeAmt.toUint256());
                delete s.positions[posId];
            }

            delete s.makers[posId];
        }

        PerpLogic.refreshRatesAndEmas(s, env, snap.spots, snap.emas);
        // Liquidation fees are outgoing margin transfers, so insolvency socialization can haircut them.
        PerpLogic.transferMargin(s, env, -liqFeeAmt.toInt128(), liquidationFeeRecipient);
    }

    /// @dev The post-backstop gate requires full equity to satisfy the liquidation margin ratio,
    /// while liquidation eligibility subtracts the prospective liquidation fee from equity first.
    /// A backstop near the accepted minimum can therefore leave the received position immediately
    /// liquidatable in the next transaction. Backstoppers who intend to keep the position should
    /// size marginIn to clear liqMarginRatio plus the full-size liquidation fee (or restore to the
    /// initial margin ratio); the gate here is a floor, not a safety guarantee.
    function backstopMaker(PerpStorage storage s, Env memory env, uint256 posId, uint128 marginIn, address posRecipient)
        external
    {
        Position memory pos = s.positions[posId];
        Maker memory maker = s.makers[posId];

        Snapshot memory snap = PerpLogic.accrue(s, env);

        uint160 sqrtPl = TickMath.getSqrtPriceAtTick(maker.tickLower);
        uint160 sqrtPu = TickMath.getSqrtPriceAtTick(maker.tickUpper);

        MakerFunding memory makerFunding = PerpLogic.makerCumlFunding(s, maker.tickLower, maker.tickUpper, snap.tick);
        MakerTimeFees memory timeFees = PerpLogic.makerFeesAccrued(s, pos, maker, makerFunding, sqrtPl, sqrtPu);
        uint256 lpFeeGrowthInsideX128 = PerpLogic.lpFeeGrowthInside(s, maker.tickLower, maker.tickUpper, snap.tick);
        uint256 lpFees = PerpLogic.makerLpFeesAccrued(maker, lpFeeGrowthInsideX128);

        int256 marginBefore;
        unchecked {
            marginBefore = pos.margin.toInt256() + lpFees.toInt256() - timeFees.total;
            pos.margin = (marginBefore + marginIn.toInt256()).toUint256().toUint128();
        }
        pos.lastCumlFundingX96 = s.cumls.fundingX96;

        maker.lastCumlFunding = makerFunding;
        maker.lastLpFeeGrowthInsideX128 = lpFeeGrowthInsideX128;
        maker.lastLongUtilEarningsX96 = s.cumls.longUtilEarningsX96;
        maker.lastShortUtilEarningsX96 = s.cumls.shortUtilEarningsX96;

        uint256 mark = PerpLogic.markPrice(env.modules.pricing, snap.spots, snap.emas);
        (uint256 val, int256 pnl) =
            PerpLogic.valPnl(pos.delta, snap.sqrtAmmPrice, sqrtPl, sqrtPu, maker.liquidity, mark);

        if (PerpLogic.isHealthy(marginBefore + pnl, val, pos.backstopMarginRatio)) revert NotLiquidatable();
        if (!PerpLogic.isHealthy(pos.margin.toInt256() + pnl, val, pos.liqMarginRatio)) revert MarginRatioTooLow();

        s.positions[posId] = pos;
        s.makers[posId] = maker;

        PerpLogic.refreshRatesAndEmas(s, env, snap.spots, snap.emas);
        PerpLogic.transferMargin(s, env, marginIn.toInt128(), address(this));
        emit MakerBackstopped(
            posId, marginIn, posRecipient, timeFees.funding, timeFees.longUtil, timeFees.shortUtil, lpFees
        );
    }

    /// @dev Eligibility deliberately subtracts only the deterministic liquidation fee from equity.
    /// The forced close additionally charges swap fees on the closed volume and realizes slippage —
    /// both from position margin — so recognition lags a fee-inclusive measure by up to the total
    /// swap-fee rate times value, and the realized equity is lower than the gate implies. Slippage
    /// is unknowable at gate time, so the gate cannot be exact; the liquidation margin ratio is the
    /// buffer that must absorb all closing costs (see MARGIN RATIOS docs above and IMarginRatios).
    function liquidateTaker(
        PerpStorage storage s,
        Env memory env,
        uint256 posId,
        address owner,
        address liquidationFeeRecipient,
        uint128 perpAmount
    ) external returns (bool burn) {
        Position memory pos = s.positions[posId];
        Taker memory taker = s.takers[posId];
        int128 oldPerpDelta = pos.delta.amount0();
        uint128 fullPerpAmount = oldPerpDelta.abs().toUint128();
        if (perpAmount == 0) revert ZeroDelta();
        if (perpAmount > fullPerpAmount) revert MaxAmtExceeded();

        Snapshot memory snap = PerpLogic.accrue(s, env);

        (uint256 valBefore, int256 pnlBefore) = PerpLogic.valPnl(pos.delta, snap.markPrice);
        (int256 accruedFees, int256 funding, uint256 util) = PerpLogic.takerFeesAccrued(s, taker, pos);
        int256 settledMargin;
        unchecked {
            settledMargin = pos.margin.toInt256() - accruedFees;
        }
        int256 liqFeeAmt =
            uint256(perpAmount).fullMulDiv(snap.markPrice, Q96).fullMulDiv(env.modules.fees.liqFee(), E6).toInt256();
        int256 equityBefore;
        unchecked {
            equityBefore = settledMargin + pnlBefore;
        }
        if (PerpLogic.isHealthy(equityBefore - liqFeeAmt, valBefore, pos.liqMarginRatio)) revert NotLiquidatable();

        int256 perpDelta = oldPerpDelta > 0 ? -perpAmount.toInt256() : perpAmount.toInt256();
        SwapResult memory sr = PerpAmmLogic.swap(s, env, perpDelta, snap);

        Delta netDelta = pos.delta + sr.delta;

        PricePair memory newSpots = PerpLogic.applyTakerSwapState(s, env, snap, oldPerpDelta, netDelta.amount0(), sr);
        int256 netMargin;
        unchecked {
            netMargin = settledMargin - sr.totalFeeAmt - liqFeeAmt;
        }
        PerpLogic.removeSwapFeesFromMargin(s, sr);

        if (netDelta.amount0() != 0) {
            if (netMargin < 0) revert NegativeMargin();
            pos.delta = netDelta;
            pos.margin = netMargin.toUint256().toUint128();
            pos.lastCumlFundingX96 = s.cumls.fundingX96;
            (uint256 valAfter, int256 pnlAfter) =
                PerpLogic.valPnl(netDelta, PerpLogic.markPrice(env.modules.pricing, newSpots, s.emas));
            if (!PerpLogic.healthImproved(equityBefore, valBefore, netMargin + pnlAfter, valAfter)) {
                revert HealthNotImproved();
            }
            s.positions[posId] = pos;
            s.takers[posId] = PerpLogic.currentTaker(s);
            emit TakerAdjusted(posId, owner, 0, sr, funding, util);
            emit TakerLiquidated(posId, perpAmount, liqFeeAmt.toUint256());
        } else {
            int256 equity;
            unchecked {
                equity = netMargin + netDelta.amount1();
            }
            uint256 remainingEquity = PerpLogic.accountBadDebt(s, equity);
            PerpLogic.closeTaker(s, env, owner, posId, remainingEquity);
            burn = true;
            emit TakerClosed(posId, owner, 0, sr, funding, util);
            emit TakerLiquidated(posId, perpAmount, liqFeeAmt.toUint256());
        }

        // Liquidation fees are outgoing margin transfers, so insolvency socialization can haircut them.
        PerpLogic.transferMargin(s, env, -liqFeeAmt.toInt128(), liquidationFeeRecipient);
    }

    /// @dev The post-backstop gate requires full equity to satisfy the liquidation margin ratio,
    /// while liquidation eligibility subtracts the prospective liquidation fee from equity first.
    /// A backstop near the accepted minimum can therefore leave the received position immediately
    /// liquidatable in the next transaction. Backstoppers who intend to keep the position should
    /// size marginIn to clear liqMarginRatio plus the full-size liquidation fee (or restore to the
    /// initial margin ratio); the gate here is a floor, not a safety guarantee.
    function backstopTaker(PerpStorage storage s, Env memory env, uint256 posId, uint128 marginIn, address posRecipient)
        external
    {
        Position memory pos = s.positions[posId];
        Taker memory taker = s.takers[posId];

        Snapshot memory snap = PerpLogic.accrue(s, env);

        (int256 accruedFees, int256 funding, uint256 util) = PerpLogic.takerFeesAccrued(s, taker, pos);
        int256 netMargin;
        unchecked {
            netMargin = pos.margin.toInt256() - accruedFees;
        }
        pos.lastCumlFundingX96 = s.cumls.fundingX96;
        taker = PerpLogic.currentTaker(s);

        (uint256 val, int256 pnl) =
            PerpLogic.valPnl(pos.delta, PerpLogic.markPrice(env.modules.pricing, snap.spots, snap.emas));

        if (PerpLogic.isHealthy(netMargin + pnl, val, pos.backstopMarginRatio)) revert NotLiquidatable();
        unchecked {
            pos.margin = (netMargin + marginIn.toInt256()).toUint256().toUint128();
        }
        if (!PerpLogic.isHealthy(pos.margin.toInt256() + pnl, val, pos.liqMarginRatio)) revert MarginRatioTooLow();

        s.positions[posId] = pos;
        s.takers[posId] = taker;

        PerpLogic.refreshRatesAndEmas(s, env, snap.spots, snap.emas);
        PerpLogic.transferMargin(s, env, marginIn.toInt128(), address(this));
        emit TakerBackstopped(posId, marginIn, posRecipient, funding, util);
    }
}
