// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import "./Constants.sol";
import "./Structs.sol";
import {PerpLogic} from "./PerpLogic.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SignedFixedPointMathLib} from "./SignedFixedPointMathLib.sol";
import {LiquidityAmounts as LiqAmts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";

/// @dev Read-only preview logic, split into its own linked library so it does not contribute to PerpLogic's
/// deployed code size. It reuses PerpLogic's internal accrual and settlement helpers (inlined here), so previews
/// and write-path settlement share the same math by construction.
library PerpPreviewLogic {
    using FixedPointMathLib for *;
    using SignedFixedPointMathLib for *;
    using SafeCastLib for *;

    /// @dev Canonical settled preview of a position's current economic state. Accrues cumulatives to the current
    /// block in memory and settles pending LP fees, funding, and utilization exactly as the write paths would, so
    /// integrators (UIs, indexers, liquidators, monitors) do not need to reconstruct lazy settlement off-chain from
    /// raw getters. Read-only: no state is modified. Backstop eligibility is exact. Liquidation eligibility estimates
    /// full-close notional at the current AMM price; the write path is authoritative because it uses the realized AMM
    /// delta and caps the reward by funds actually available from the position.
    function previewPosition(PerpStorage storage s, Env memory env, uint256 posId)
        external
        view
        returns (PositionPreview memory pv)
    {
        (Snapshot memory snap, Cumulatives memory cumls) = PerpLogic.previewAccrue(s, env);
        Position memory pos = s.positions[posId];
        Maker memory maker = s.makers[posId];
        pv.markPrice = snap.markPrice;

        uint256 val;
        int256 pnl;
        if (maker.liquidity != 0) {
            pv.isMaker = true;
            uint160 sqrtPl = TickMath.getSqrtPriceAtTick(maker.tickLower);
            uint160 sqrtPu = TickMath.getSqrtPriceAtTick(maker.tickUpper);

            MakerFunding memory makerFunding =
                PerpLogic.makerCumlFunding(s, cumls, maker.tickLower, maker.tickUpper, snap.tick);
            MakerTimeFees memory timeFees = PerpLogic.makerFeesAccrued(cumls, pos, maker, makerFunding, sqrtPl, sqrtPu);
            pv.pendingLpFees = PerpLogic.makerLpFeesAccrued(
                maker, PerpLogic.lpFeeGrowthInside(s, maker.tickLower, maker.tickUpper, snap.tick)
            );
            pv.pendingFunding = timeFees.funding;
            pv.pendingUtil = timeFees.longUtil + timeFees.shortUtil;
            unchecked {
                pv.settledMargin = pos.margin.toInt256() + pv.pendingLpFees.toInt256() - timeFees.total;
            }
            (val, pnl) = PerpLogic.valPnl(pos.delta, snap.sqrtAmmPrice, sqrtPl, sqrtPu, maker.liquidity, snap.markPrice);
        } else {
            (int256 total, int256 funding, uint256 util) = PerpLogic.takerFeesAccrued(cumls, s.takers[posId], pos);
            pv.pendingFunding = funding;
            pv.pendingUtil = util;
            unchecked {
                pv.settledMargin = pos.margin.toInt256() - total;
            }
            (val, pnl) = PerpLogic.valPnl(pos.delta, snap.markPrice);
        }

        pv.value = val;
        pv.unrealizedPnl = pnl;
        unchecked {
            pv.equity = pv.settledMargin + pnl;
        }

        // Estimate the full-close fee from current executable AMM value rather than mark value. Actual liquidation
        // tentatively executes first and uses the realized delta, so this flag can differ at slippage-sensitive edges.
        uint256 estimatedCloseNotional;
        uint256 availableForLiqFee;
        if (pv.isMaker) {
            uint160 sqrtPl = TickMath.getSqrtPriceAtTick(maker.tickLower);
            uint160 sqrtPu = TickMath.getSqrtPriceAtTick(maker.tickUpper);
            (uint256 perps, uint256 usd) =
                LiqAmts.getAmountsForLiquidity(snap.sqrtAmmPrice, sqrtPl, sqrtPu, maker.liquidity);
            estimatedCloseNotional = usd + perps.fullMulDiv(snap.spots.ammPrice, Q96);
            if (pv.settledMargin > 0) availableForLiqFee = pv.settledMargin.toUint256();
        } else {
            estimatedCloseNotional = pos.delta.amount0().abs().fullMulDiv(snap.spots.ammPrice, Q96);
            (, int256 pnlAtAmm) = PerpLogic.valPnl(pos.delta, snap.spots.ammPrice);
            int256 estimatedRealizedEquity;
            unchecked {
                estimatedRealizedEquity = pv.settledMargin + pnlAtAmm;
            }
            if (estimatedRealizedEquity > 0) availableForLiqFee = estimatedRealizedEquity.toUint256();
        }
        uint256 nominalLiqFee = estimatedCloseNotional.fullMulDiv(env.modules.fees.liqFee(), E6);
        int256 liqFeeAmt = FixedPointMathLib.min(nominalLiqFee, availableForLiqFee).toInt256();
        pv.meetsInitialMargin = PerpLogic.isHealthy(pv.equity, val, pos.initMarginRatio);
        pv.liquidatable = !PerpLogic.isHealthy(pv.equity - liqFeeAmt, val, pos.liqMarginRatio);
        pv.backstoppable = !PerpLogic.isHealthy(pv.equity, val, pos.backstopMarginRatio);
    }
}
