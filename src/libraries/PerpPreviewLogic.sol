// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {toBalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {LiquidityAmounts as LiqAmts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {FixedPointMathLib} from "solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "solady/src/utils/SafeCastLib.sol";

import {E6, Q96} from "./Constants.sol";
import {PerpLogic} from "./PerpLogic.sol";
import {PerpUtilizationLogic} from "./PerpUtilizationLogic.sol";
import {Cumulatives, Maker, MakerFunding, PerpStorage, Position, PositionPreview, Snapshot} from "./Structs.sol";

/// @title PerpPreviewLogic
/// @notice Previews settled position state without modifying storage.
library PerpPreviewLogic {
    using FixedPointMathLib for *;
    using SafeCastLib for *;

    /// @dev Canonical settled preview of a position's current economic state. Accrues cumulatives to the current
    /// block in memory and settles pending LP fees, funding, and utilization exactly as the write paths would, so
    /// integrators (UIs, indexers, liquidators, monitors) do not need to reconstruct lazy settlement off-chain from
    /// raw getters. Read-only: no state is modified. The liquidatable/backstoppable flags mirror the eligibility
    /// gates of liquidateMaker/liquidateTaker/backstop* at full size; an eligible action can still revert for
    /// unrelated reasons (physical capacity, price impact, USDC transfer failures).
    ///
    /// @param s The market storage to read.
    /// @param poolId The market's Uniswap V4 pool ID.
    /// @param posId The position ID.
    /// @return pv The settled preview and current health flags.
    function previewPosition(PerpStorage storage s, PoolId poolId, uint256 posId)
        external
        view
        returns (PositionPreview memory pv)
    {
        (Snapshot memory snap, Cumulatives memory cumls) = PerpLogic.previewAccrue(s, poolId);
        Position memory pos = s.positions[posId];
        Maker memory maker = s.makers[posId];
        pv.markPrice = snap.markPrice;

        uint256 val;
        int256 pnl;
        uint256 fullLiqVal;
        uint256 markFeeBase;
        if (maker.liquidity != 0) {
            pv.isMaker = true;
            uint160 sqrtPl = TickMath.getSqrtPriceAtTick(maker.tickLower);
            uint160 sqrtPu = TickMath.getSqrtPriceAtTick(maker.tickUpper);

            MakerFunding memory makerFunding =
                PerpLogic.makerCumlFunding(s, cumls, maker.tickLower, maker.tickUpper, snap.tick, sqrtPu);
            int256 funding = PerpLogic.makerFundingAccrued(cumls, pos, maker, makerFunding, sqrtPl, sqrtPu);
            uint256 growth = PerpLogic.lpFeeGrowthInside(s, maker.tickLower, maker.tickUpper, snap.tick);
            // LP fee growth wraps by design, as in Uniswap; only deltas are meaningful.
            unchecked {
                growth += PerpUtilizationLogic.previewGrowth(
                    s,
                    poolId,
                    maker,
                    cumls.longUtilPaymentsX96 - s.cumls.longUtilPaymentsX96,
                    cumls.shortUtilPaymentsX96 - s.cumls.shortUtilPaymentsX96
                );
            }
            pv.pendingLpFees = PerpLogic.makerLpFeesAccrued(maker, growth);
            pv.pendingFunding = funding;
            pv.settledMargin = pos.margin.toInt256() + pv.pendingLpFees.toInt256() - funding;
            (val, pnl) = PerpLogic.valPnl(pos.delta, snap.sqrtAmmPrice, sqrtPl, sqrtPu, maker.liquidity, snap.markPrice);
            // Live residual for the payable-fee cap; the nominal fee uses mark-clamped inventory below.
            (uint256 perps, uint256 usd) =
                LiqAmts.getAmountsForLiquidity(snap.sqrtAmmPrice, sqrtPl, sqrtPu, maker.liquidity);
            (fullLiqVal,) =
                PerpLogic.valPnl(pos.delta + toBalanceDelta(perps.toInt128(), usd.toInt128()), snap.markPrice);
            markFeeBase = PerpLogic.makerMarkLiqFeeBase(
                pos.delta, sqrtPl, sqrtPu, maker.liquidity, maker.liquidity, snap.markPrice
            );
        } else {
            (int256 total, int256 funding, uint256 util) = PerpLogic.takerFeesAccrued(cumls, s.takers[posId], pos);
            pv.pendingFunding = funding;
            pv.pendingUtil = util;
            pv.pendingReserveUtil = PerpUtilizationLogic.reserveAccrued(cumls, s.takers[posId], pos.delta.amount0());
            pv.settledMargin = pos.margin.toInt256() - total;
            (val, pnl) = PerpLogic.valPnl(pos.delta, snap.markPrice);
        }

        pv.value = val;
        pv.unrealizedPnl = pnl;
        pv.equity = pv.settledMargin + pnl;

        uint256 nominalLiqFee = pv.isMaker
            ? markFeeBase.fullMulDiv(s.modules.fees.liqFee(), E6)
            : pos.delta.amount0().abs().fullMulDiv(snap.markPrice, Q96).fullMulDiv(s.modules.fees.liqFee(), E6);
        pv.nominalLiqFee = nominalLiqFee;
        // Makers reserve the full-removal residual's taker liquidation buffer. A full-size taker preview has no
        // residual (`fullLiqVal` is zero), so this is the full-close cap. A partial taker call reserves the
        // worst-case remainder close on top, which this full-size figure does not.
        (, uint24 takerLiqMr,) = s.modules.marginRatios.takerMarginRatios();
        pv.payableLiqFee =
            PerpLogic.capLiqFee(nominalLiqFee, pv.equity - fullLiqVal.fullMulDivUp(takerLiqMr, E6).toInt256());
        // Live ratios for the position's current side, mirroring what the write paths read (see IMarginRatios).
        (uint24 initMr, uint24 liqMr, uint24 backstopMr) =
            pv.isMaker ? s.modules.marginRatios.makerMarginRatios() : s.modules.marginRatios.takerMarginRatios();
        // Admission uses cash-backed equity: unrealized profit never counts toward initial margin.
        int256 admissionEquity = PerpLogic.admissionEquity(pv.settledMargin, pnl);
        pv.meetsInitialMargin = PerpLogic.isHealthy(admissionEquity, val, initMr);
        pv.liquidatable = !PerpLogic.isHealthy(pv.equity - nominalLiqFee.toInt256(), val, liqMr);
        pv.backstoppable = !PerpLogic.isHealthy(pv.equity, val, backstopMr);
    }
}
