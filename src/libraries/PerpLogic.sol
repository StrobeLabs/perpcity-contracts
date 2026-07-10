// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import "./Errors.sol";
import "./Events.sol";
import "./Constants.sol";
import "./Structs.sol";
import {PerpAmmLogic} from "./PerpAmmLogic.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SignedFixedPointMathLib} from "./SignedFixedPointMathLib.sol";
import {BalanceDelta as Delta, toBalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {LiquidityAmounts as LiqAmts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {ModifyLiquidityParams as LiqParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

/// @dev OVERVIEW
/// This library contains the core accounting, AMM, and risk logic for a single perp market. It is stateless: Perp owns
/// persistent storage, ERC-721 position tokens, admin controls, and the Uniswap V4 unlock callback, while this library
/// mutates PerpStorage through a storage pointer and uses Env for module and market context.
///
/// @dev UNITS AND SIGN CONVENTIONS
/// Shared units and BalanceDelta sign conventions are defined in Structs.sol. In short, amount0 is the signed perp
/// balance and amount1 is the signed USD balance. Positive values are assets held by a position; negative values are
/// debts owed by a position. Position equity is margin plus unrealized PnL after settled funding and fees.
///
/// @dev UNISWAP V4 ACCOUNTING
/// Each market is backed by a dedicated Uniswap V4 pool whose currencies are valueless accounting tokens. PerpLogic
/// initiates pool operations by calling POOL_MANAGER.unlock(). Perp.unlockCallback performs the requested pool
/// operation and mints or burns PoolManager ERC-6909 claim balances to settle accounting-token deltas.
///
/// PerpLogic treats returned pool deltas as the source of truth for position inventory and debt. Users never receive
/// accounting tokens or ERC-6909 claim balances directly; user-facing collateral transfers are USDC margin movements.
///
/// @dev MAKER POSITIONS
/// Makers provide passive Uniswap V4 liquidity over a tick range. The resulting accounting-token deltas are recorded as
/// the maker's position inventory or debt, and the position's liquidity contributes long and short capacity that taker
/// open interest can consume. Makers earn LP fees from in-range taker volume and utilization earnings from capacity
/// consumed by takers.
///
/// Maker funding is tracked with cumulative values at initialized ticks. As swaps cross ticks, PerpLogic updates tick
/// funding state so maker range exposure can be settled later. When a maker removes all liquidity, any remaining USD
/// balance is settled into margin. If residual perp exposure remains, the NFT is kept and the position converts into a
/// taker position with taker margin ratios; otherwise the position closes and the NFT is burned by Perp.
///
/// @dev TAKER POSITIONS
/// Takers use AMM swaps to buy or sell perp exposure. Positive perp delta is long exposure; negative perp delta is
/// short exposure. Taker open interest is updated from the position's signed perp balance and must remain within maker
/// supplied capacity. Amount limits bound the USD paid on buys or received on sells.
///
/// Taker swaps are all-or-nothing: if the AMM does not fill the requested perp delta exactly, the trade reverts. Closing
/// a taker position requires reducing perp exposure to zero; remaining USD equity is paid out or bad debt is accounted.
///
/// @dev ACCRUAL, FUNDING, AND UTILIZATION
/// Before position-changing actions, PerpLogic accrues global funding and utilization cumulatives using the previous
/// rates and elapsed time. It also snapshots the current AMM price, index, EMAs, and mark price for use throughout the
/// action. After actions that change spots, open interest, or capacity, PerpLogic refreshes EMAs and asks modules for
/// new funding and utilization rates.
///
/// Accrual is lazy and does not split elapsed time across external beacon updates. If the beacon index changes while a
/// market is idle, the next touch or market action accrues the full idle interval at the previously cached funding rate
/// and mark price; the funding and mark prices implied by the new index only apply after rates are refreshed. Keepers
/// can reduce this path-dependence by touching markets when beacon updates occur.
///
/// Funding is settled against position margin when a position is adjusted, liquidated, backstopped, closed, or
/// converted. Positive settled funding is subtracted from margin; negative settled funding credits margin. Utilization
/// payments are charged to takers over time and credited to makers that supplied consumed capacity.
///
/// @dev FEES AND SOLVENCY
/// Taker swaps pay fees on absolute USD volume. LP fees are donated back through the Uniswap V4 pool. Creator and
/// protocol fees accrue in FeeFund, while insurance fees first repay outstanding bad debt before rebuilding insurance.
/// The protocol fee used for a swap is the cached value in Env, synced by Perp from ProtocolFeeManager.
///
/// If a closed or liquidated position has negative equity, insurance covers the loss first and any remainder becomes
/// bad debt. While bad debt exists, outgoing margin and fee payouts are socialized by charging a recapitalization
/// amount against payouts. New insurance inflows repay bad debt before increasing the insurance balance.
///
/// @dev MARGIN RATIOS, LIQUIDATIONS & BACKSTOPS
/// Opened or converted positions must satisfy initial margin requirements, and live positions store liquidation and
/// backstop thresholds from the MarginRatios module. Liquidation is permissionless once a position falls below its
/// liquidation threshold and pays the liquidator a fee from position margin. Backstopping is permissionless once a
/// position falls below its backstop threshold; the backstopper adds margin, must restore the position above its
/// liquidation threshold, and receives the NFT from Perp. A full liquidation that pays residual equity to a position
/// owner may revert if that owner cannot receive USDC; such positions can still become eligible for backstopping once
/// they fall below the backstop threshold.
///
/// The backstop restoration gate checks full equity against the liquidation margin ratio, whereas liquidation
/// eligibility subtracts the prospective liquidation fee from equity first. The gate is therefore a floor, not a
/// safety guarantee: a minimum-accepted backstop can be liquidatable in the very next transaction, and backstoppers
/// are responsible for sizing the added margin above liqMarginRatio plus the liquidation fee if they intend to hold.
///
/// Taker liquidation eligibility subtracts only the explicit liquidation fee from equity; the forced close then also
/// charges swap fees on the closed volume and realizes slippage, all from position margin. Eligibility therefore lags
/// a fee-inclusive health measure by up to the swap-fee rate times position value, and the taker liquidation margin
/// ratio is the buffer that must absorb these closing costs: modules must set it comfortably above the liquidation-fee
/// rate plus the total swap-fee rate plus a slippage allowance, or boundary liquidations can realize bad debt.
///
/// Margin ratios are snapshots, not live values: init/liq/backstop thresholds are read from the MarginRatios module
/// only when a position's risk profile is created — maker open, taker open, or maker-to-taker conversion — and are
/// stored on the position. Margin and exposure adjustments (including adjustTaker exposure increases) re-check health
/// against the stored thresholds without resampling, and liquidation and backstop eligibility use the stored values.
/// A module output change, or swapping the module itself, therefore only governs positions opened or converted
/// afterwards; existing positions are grandfathered at their recorded tiers even when they enlarge exposure. Dynamic
/// or skew-aware margin modules that expect live tier enforcement on outstanding positions are unsupported by these
/// semantics and must not be used expecting otherwise (see IMarginRatios SNAPSHOT SEMANTICS).
///
/// Risk checks also enforce utilization bounds and price-impact bounds. Trades or liquidity removals revert if they
/// would leave taker open interest above available capacity. Swaps revert if the post-swap AMM price is outside the
/// sqrt-price bounds returned by the PriceImpact module.
///
/// @dev TRUST ASSUMPTIONS
/// Modules are trusted market configuration. A malicious or misconfigured module can affect mark price, funding,
/// utilization fees, swap fees, margin requirements, liquidation eligibility, and whether trades are accepted.

library PerpLogic {
    using FixedPointMathLib for *;
    using SignedFixedPointMathLib for *;
    using SafeCastLib for *;

    function openMaker(PerpStorage storage s, Env memory env, uint256 posId, OpenMakerParams calldata p) external {
        if (p.margin < MIN_OPENING_MARGIN) revert MarginTooLow();
        if (p.tickLower < MIN_TICK || p.tickUpper > MAX_TICK) revert TicksOutOfBounds();
        if (p.liquidity == 0) revert ZeroLiquidity();

        Snapshot memory snap = accrue(s, env);

        if (!isTickInitialized(env.poolId, p.tickLower)) initTick(s, p.tickLower, snap.tick);
        if (!isTickInitialized(env.poolId, p.tickUpper)) initTick(s, p.tickUpper, snap.tick);

        Delta delta = modifyLiq(posId, p.tickLower, p.tickUpper, p.liquidity.toInt128());
        checkMakerAmountLimits(p.liquidity.toInt128(), delta, p.maxAmt0In, p.maxAmt1In);

        uint160 sqrtPl = TickMath.getSqrtPriceAtTick(p.tickLower);
        uint160 sqrtPu = TickMath.getSqrtPriceAtTick(p.tickUpper);

        (uint256 longX64, uint256 shortX64) = calcCapacityX64(snap.sqrtAmmPrice, sqrtPl, sqrtPu, p.liquidity);
        Capacity memory cap = Capacity((longX64 >> 64).toUint128(), (shortX64 >> 64).toUint128());
        checkCapacityIncrement(cap);
        updateCapacity(s, cap, true);

        (uint24 initMr, uint24 liqMr, uint24 backstopMr) = env.modules.marginRatios.makerMarginRatios();
        s.positions[posId] = Position(delta, p.margin, initMr, liqMr, backstopMr, s.cumls.fundingX96);

        s.makers[posId] = Maker({
            tickLower: p.tickLower,
            tickUpper: p.tickUpper,
            liquidity: p.liquidity,
            lastLpFeeGrowthInsideX128: lpFeeGrowthInside(s, p.tickLower, p.tickUpper, snap.tick),
            lastLongUtilEarningsX96: s.cumls.longUtilEarningsX96,
            lastShortUtilEarningsX96: s.cumls.shortUtilEarningsX96,
            capacity: cap,
            capacityLongRemX64: uint64(longX64),
            capacityShortRemX64: uint64(shortX64),
            lastCumlFunding: makerCumlFunding(s, p.tickLower, p.tickUpper, snap.tick)
        });

        (uint256 val, int256 pnl) = valPnl(delta, snap.sqrtAmmPrice, sqrtPl, sqrtPu, p.liquidity, snap.markPrice);
        if (!isHealthy(p.margin.toInt256() + pnl, val, initMr)) revert MarginRatioTooLow();

        refreshRatesAndEmas(s, env, snap.spots, snap.emas);
        transferMargin(s, p.margin.toInt128(), address(this));
        emit MakerOpened(posId, p.holder);
    }

    function adjustMaker(PerpStorage storage s, Env memory env, AdjustMakerParams calldata p, address owner)
        external
        returns (bool burn)
    {
        Position memory pos = s.positions[p.posId];
        Maker memory maker = s.makers[p.posId];

        Snapshot memory snap = accrue(s, env);
        uint128 oldLiquidity = maker.liquidity;

        uint256 lpFeeGrowthInsideX128 = lpFeeGrowthInside(s, maker.tickLower, maker.tickUpper, snap.tick);
        uint256 lpFees = makerLpFeesAccrued(maker, lpFeeGrowthInsideX128);

        Delta delta = modifyLiq(p.posId, maker.tickLower, maker.tickUpper, p.liquidityDelta);
        checkMakerAmountLimits(p.liquidityDelta, delta, p.amt0Limit, p.amt1Limit);

        uint160 sqrtPl = TickMath.getSqrtPriceAtTick(maker.tickLower);
        uint160 sqrtPu = TickMath.getSqrtPriceAtTick(maker.tickUpper);

        MakerFunding memory makerFunding = makerCumlFunding(s, maker.tickLower, maker.tickUpper, snap.tick);
        MakerTimeFees memory timeFees = makerFeesAccrued(s, pos, maker, makerFunding, sqrtPl, sqrtPu);

        unchecked {
            pos.margin =
                (pos.margin.toInt256() + p.marginDelta + lpFees.toInt256() - timeFees.total).toUint256().toUint128();
        }
        pos.delta = pos.delta + delta;
        pos.lastCumlFundingX96 = s.cumls.fundingX96;

        unchecked {
            maker.liquidity = (oldLiquidity.toInt128() + p.liquidityDelta).toUint256().toUint128();
        }
        maker.lastLongUtilEarningsX96 = s.cumls.longUtilEarningsX96;
        maker.lastShortUtilEarningsX96 = s.cumls.shortUtilEarningsX96;
        maker.lastCumlFunding = makerFunding;
        maker.lastLpFeeGrowthInsideX128 = lpFeeGrowthInsideX128;

        if (p.liquidityDelta > 0) {
            (uint256 longX64, uint256 shortX64) =
                calcCapacityX64(snap.sqrtAmmPrice, sqrtPl, sqrtPu, p.liquidityDelta.abs().toUint128());
            // reject on the increment's own whole-atom part so dust additions cannot ride remainder carry
            checkCapacityIncrement(Capacity((longX64 >> 64).toUint128(), (shortX64 >> 64).toUint128()));
            updateCapacity(s, creditCapacityX64(maker, longX64, shortX64), true);
        } else if (p.liquidityDelta < 0) {
            uint128 removedLiquidity = p.liquidityDelta.abs().toUint128();
            updateCapacity(s, prorateCapacityX64(maker, removedLiquidity, oldLiquidity), false);
        }

        if (p.marginDelta < 0 && pos.margin.toInt256() < INT_MIN_OPENING_MARGIN) revert MarginTooLow();
        transferMargin(s, p.marginDelta, msg.sender);

        if (maker.liquidity != 0) {
            (uint256 val, int256 pnl) =
                valPnl(pos.delta, snap.sqrtAmmPrice, sqrtPl, sqrtPu, maker.liquidity, snap.markPrice);
            uint24 refMr = p.marginDelta < 0 ? pos.initMarginRatio : pos.liqMarginRatio;
            if (!isHealthy(pos.margin.toInt256() + pnl, val, refMr)) revert MarginRatioTooLow();

            s.positions[p.posId] = pos;
            s.makers[p.posId] = maker;
            emit MakerAdjusted(
                p.posId,
                owner,
                p.marginDelta,
                p.liquidityDelta,
                timeFees.funding,
                timeFees.longUtil,
                timeFees.shortUtil,
                lpFees
            );
        } else {
            deleteTicks(s, env.poolId, maker.tickLower, maker.tickUpper);

            if (pos.delta.amount0() != 0) {
                // Conversions re-enter the taker book, so settled margin must meet the same opening
                // floor as openTaker; otherwise fee-eroded makers could mint sub-floor taker dust
                // that consumes OI capacity but is uneconomic to liquidate or backstop. The maker
                // can top up past the floor with a positive marginDelta in this same call.
                if (pos.margin < MIN_OPENING_MARGIN) revert MarginTooLow();
                // The quote leg stays in the taker delta (as for any taker) so the health gate
                // values the full residual position; folding it into margin demanded quote
                // prepayment even when the perp leg left the position solvent.
                (uint256 val, int256 pnl) = valPnl(pos.delta, snap.markPrice);
                (uint24 initMr, uint24 liqMr, uint24 backstopMr) = env.modules.marginRatios.takerMarginRatios();
                pos.initMarginRatio = initMr;
                pos.liqMarginRatio = liqMr;
                pos.backstopMarginRatio = backstopMr;
                if (!isHealthy(pos.margin.toInt256() + pnl, val, initMr)) revert MarginRatioTooLow();

                Taker memory taker = currentTaker(s);

                s.positions[p.posId] = pos;
                s.takers[p.posId] = taker;
                updateOpenInterest(s, 0, pos.delta.amount0());
                emit MakerConverted(
                    p.posId,
                    owner,
                    p.marginDelta,
                    p.liquidityDelta,
                    timeFees.funding,
                    timeFees.longUtil,
                    timeFees.shortUtil,
                    lpFees
                );
            } else {
                int256 equity;
                unchecked {
                    equity = pos.margin.toInt256() + pos.delta.amount1();
                }
                if (equity < 0) revert NegativeMargin();
                transferMargin(s, -equity.toInt128(), msg.sender);
                burn = true;
                emit MakerClosed(
                    p.posId,
                    owner,
                    p.marginDelta,
                    p.liquidityDelta,
                    timeFees.funding,
                    timeFees.longUtil,
                    timeFees.shortUtil,
                    lpFees
                );
                delete s.positions[p.posId];
            }

            delete s.makers[p.posId];
        }

        refreshRatesAndEmas(s, env, snap.spots, snap.emas);
    }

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

        Snapshot memory snap = accrue(s, env);

        uint160 sqrtPl = TickMath.getSqrtPriceAtTick(maker.tickLower);
        uint160 sqrtPu = TickMath.getSqrtPriceAtTick(maker.tickUpper);

        (uint256 valBefore, int256 pnlBefore) =
            valPnl(pos.delta, snap.sqrtAmmPrice, sqrtPl, sqrtPu, maker.liquidity, snap.markPrice);
        MakerFunding memory makerFunding = makerCumlFunding(s, maker.tickLower, maker.tickUpper, snap.tick);
        MakerTimeFees memory timeFees = makerFeesAccrued(s, pos, maker, makerFunding, sqrtPl, sqrtPu);
        uint256 lpFeeGrowthInsideX128 = lpFeeGrowthInside(s, maker.tickLower, maker.tickUpper, snap.tick);
        uint256 lpFees = makerLpFeesAccrued(maker, lpFeeGrowthInsideX128);

        Delta delta = modifyLiq(posId, maker.tickLower, maker.tickUpper, -liquidityAmount.toInt128());

        int256 marginBeforeLiqFee;
        unchecked {
            marginBeforeLiqFee = pos.margin.toInt256() + lpFees.toInt256() - timeFees.total;
        }
        pos.delta = pos.delta + delta;
        pos.lastCumlFundingX96 = s.cumls.fundingX96;

        updateCapacity(s, prorateCapacityX64(maker, liquidityAmount, oldLiquidity), false);

        int256 liqFeeAmt =
            valBefore.fullMulDiv(liquidityAmount, oldLiquidity).fullMulDiv(env.modules.fees.liqFee(), E6).toInt256();
        int256 equityBefore;
        unchecked {
            equityBefore = marginBeforeLiqFee + pnlBefore;
        }
        if (isHealthy(equityBefore - liqFeeAmt, valBefore, pos.liqMarginRatio)) revert NotLiquidatable();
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
                valPnl(pos.delta, snap.sqrtAmmPrice, sqrtPl, sqrtPu, maker.liquidity, snap.markPrice);
            if (!healthImproved(equityBefore, valBefore, netMargin + pnlAfter, valAfter)) revert HealthNotImproved();
            s.positions[posId] = pos;
            s.makers[posId] = maker;
            emit MakerAdjusted(posId, owner, 0, 0, timeFees.funding, timeFees.longUtil, timeFees.shortUtil, lpFees);
            emit MakerLiquidated(posId, liquidityAmount, liqFeeAmt.toUint256());
        } else {
            deleteTicks(s, env.poolId, maker.tickLower, maker.tickUpper);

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
                Taker memory taker = currentTaker(s);
                s.takers[posId] = taker;
                updateOpenInterest(s, 0, pos.delta.amount0());
                emit MakerConverted(posId, owner, 0, 0, timeFees.funding, timeFees.longUtil, timeFees.shortUtil, lpFees);
                emit MakerLiquidated(posId, liquidityAmount, liqFeeAmt.toUint256());
            } else {
                int256 equity;
                unchecked {
                    equity = netMargin + pos.delta.amount1();
                }
                uint256 remainingEquity = accountBadDebt(s, equity);
                pos.margin = remainingEquity.toUint128();
                transferMargin(s, -pos.margin.toInt128(), owner);
                burn = true;
                emit MakerClosed(posId, owner, 0, 0, timeFees.funding, timeFees.longUtil, timeFees.shortUtil, lpFees);
                emit MakerLiquidated(posId, liquidityAmount, liqFeeAmt.toUint256());
                delete s.positions[posId];
            }

            delete s.makers[posId];
        }

        refreshRatesAndEmas(s, env, snap.spots, snap.emas);
        // Liquidation fees are outgoing margin transfers, so insolvency socialization can haircut them.
        transferMargin(s, -liqFeeAmt.toInt128(), liquidationFeeRecipient);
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

        Snapshot memory snap = accrue(s, env);

        uint160 sqrtPl = TickMath.getSqrtPriceAtTick(maker.tickLower);
        uint160 sqrtPu = TickMath.getSqrtPriceAtTick(maker.tickUpper);

        MakerFunding memory makerFunding = makerCumlFunding(s, maker.tickLower, maker.tickUpper, snap.tick);
        MakerTimeFees memory timeFees = makerFeesAccrued(s, pos, maker, makerFunding, sqrtPl, sqrtPu);
        uint256 lpFeeGrowthInsideX128 = lpFeeGrowthInside(s, maker.tickLower, maker.tickUpper, snap.tick);
        uint256 lpFees = makerLpFeesAccrued(maker, lpFeeGrowthInsideX128);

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

        uint256 mark = markPrice(env.modules.pricing, snap.spots, snap.emas);
        (uint256 val, int256 pnl) = valPnl(pos.delta, snap.sqrtAmmPrice, sqrtPl, sqrtPu, maker.liquidity, mark);

        if (isHealthy(marginBefore + pnl, val, pos.backstopMarginRatio)) revert NotLiquidatable();
        if (!isHealthy(pos.margin.toInt256() + pnl, val, pos.liqMarginRatio)) revert MarginRatioTooLow();

        s.positions[posId] = pos;
        s.makers[posId] = maker;

        refreshRatesAndEmas(s, env, snap.spots, snap.emas);
        transferMargin(s, marginIn.toInt128(), address(this));
        emit MakerBackstopped(
            posId, marginIn, posRecipient, timeFees.funding, timeFees.longUtil, timeFees.shortUtil, lpFees
        );
    }

    function openTaker(PerpStorage storage s, Env memory env, uint256 posId, OpenTakerParams calldata p) external {
        if (p.margin < MIN_OPENING_MARGIN) revert MarginTooLow();
        if (p.perpDelta == 0) revert ZeroDelta();

        // The post-open OI is fully determined by p.perpDelta, so capacity-exceeding opens are
        // rejected before paying for the swap. Exact: nothing before updateOpenInterest changes
        // oi or cap, and the swap fills perpDelta all-or-nothing. The post-swap check in
        // updateOpenInterest remains the authoritative state update.
        checkUtilization(nextOpenInterest(s.oi, 0, p.perpDelta), s.cap);

        Snapshot memory snap = accrue(s, env);

        SwapResult memory sr = PerpAmmLogic.swap(s, env, p.perpDelta, snap);
        checkTakerAmountLimits(sr.delta, p.amt1Limit);

        PricePair memory newSpots = applyTakerSwapState(s, env, snap, 0, sr.delta.amount0(), sr);

        int256 netMargin;
        unchecked {
            netMargin = p.margin.toInt256() - sr.totalFeeAmt;
        }
        if (netMargin < INT_MIN_OPENING_MARGIN) revert MarginTooLow();
        (uint24 initMr, uint24 liquidationMr, uint24 backstopMr) = env.modules.marginRatios.takerMarginRatios();

        s.positions[posId] = Position(
            sr.delta, netMargin.toUint256().toUint128(), initMr, liquidationMr, backstopMr, s.cumls.fundingX96
        );
        s.takers[posId] = currentTaker(s);

        (uint256 val, int256 pnl) = valPnl(sr.delta, markPrice(env.modules.pricing, newSpots, s.emas));
        if (!isHealthy(netMargin + pnl, val, initMr)) revert MarginRatioTooLow();

        transferMargin(s, p.margin.toInt128(), address(this));
        removeSwapFeesFromMargin(s, sr);
        emit TakerOpened(posId, p.holder, p.margin, sr);
    }

    function adjustTaker(PerpStorage storage s, Env memory env, AdjustTakerParams calldata p, address owner)
        external
        returns (bool burn)
    {
        Position memory pos = s.positions[p.posId];
        Taker memory taker = s.takers[p.posId];

        // Same pre-swap rejection as openTaker: the post-adjust OI is fully determined by the
        // current delta and p.perpDelta before the swap runs.
        if (p.perpDelta != 0) {
            checkUtilization(nextOpenInterest(s.oi, pos.delta.amount0(), pos.delta.amount0() + p.perpDelta), s.cap);
        }

        Snapshot memory snap = accrue(s, env);

        SwapResult memory sr = PerpAmmLogic.swap(s, env, p.perpDelta, snap);
        checkTakerAmountLimits(sr.delta, p.amt1Limit);

        Delta netDelta = pos.delta + sr.delta;
        PricePair memory newSpots = applyTakerSwapState(s, env, snap, pos.delta.amount0(), netDelta.amount0(), sr);

        (int256 accruedFees, int256 funding, uint256 util) = takerFeesAccrued(s, taker, pos);
        int256 netMargin;
        unchecked {
            netMargin = pos.margin.toInt128() + p.marginDelta - accruedFees - sr.totalFeeAmt;
        }
        removeSwapFeesFromMargin(s, sr);

        pos.delta = netDelta;
        pos.lastCumlFundingX96 = s.cumls.fundingX96;
        taker = currentTaker(s);

        if (p.marginDelta < 0 && netMargin < INT_MIN_OPENING_MARGIN) revert MarginTooLow();
        transferMargin(s, p.marginDelta, msg.sender);

        if (pos.delta.amount0() != 0) {
            if (netMargin < 0) revert NegativeMargin();
            pos.margin = netMargin.toUint256().toUint128();

            (uint256 val, int256 pnl) = valPnl(netDelta, markPrice(env.modules.pricing, newSpots, s.emas));
            uint24 refMr = p.marginDelta < 0 ? pos.initMarginRatio : pos.liqMarginRatio;
            if (!isHealthy(netMargin + pnl, val, refMr)) revert MarginRatioTooLow();

            s.positions[p.posId] = pos;
            s.takers[p.posId] = taker;
            emit TakerAdjusted(p.posId, owner, p.marginDelta, sr, funding, util);
        } else {
            int256 equity;
            unchecked {
                equity = netMargin + netDelta.amount1();
            }
            if (equity < 0) revert NegativeEquity();
            closeTaker(s, msg.sender, p.posId, equity.toUint256());
            burn = true;
            emit TakerClosed(p.posId, owner, p.marginDelta, sr, funding, util);
        }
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

        Snapshot memory snap = accrue(s, env);

        (uint256 valBefore, int256 pnlBefore) = valPnl(pos.delta, snap.markPrice);
        (int256 accruedFees, int256 funding, uint256 util) = takerFeesAccrued(s, taker, pos);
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
        if (isHealthy(equityBefore - liqFeeAmt, valBefore, pos.liqMarginRatio)) revert NotLiquidatable();

        int256 perpDelta = oldPerpDelta > 0 ? -perpAmount.toInt256() : perpAmount.toInt256();
        SwapResult memory sr = PerpAmmLogic.swap(s, env, perpDelta, snap);

        Delta netDelta = pos.delta + sr.delta;

        PricePair memory newSpots = applyTakerSwapState(s, env, snap, oldPerpDelta, netDelta.amount0(), sr);
        int256 netMargin;
        unchecked {
            netMargin = settledMargin - sr.totalFeeAmt - liqFeeAmt;
        }
        removeSwapFeesFromMargin(s, sr);

        if (netDelta.amount0() != 0) {
            if (netMargin < 0) revert NegativeMargin();
            pos.delta = netDelta;
            pos.margin = netMargin.toUint256().toUint128();
            pos.lastCumlFundingX96 = s.cumls.fundingX96;
            (uint256 valAfter, int256 pnlAfter) = valPnl(netDelta, markPrice(env.modules.pricing, newSpots, s.emas));
            if (!healthImproved(equityBefore, valBefore, netMargin + pnlAfter, valAfter)) revert HealthNotImproved();
            s.positions[posId] = pos;
            s.takers[posId] = currentTaker(s);
            emit TakerAdjusted(posId, owner, 0, sr, funding, util);
            emit TakerLiquidated(posId, perpAmount, liqFeeAmt.toUint256());
        } else {
            int256 equity;
            unchecked {
                equity = netMargin + netDelta.amount1();
            }
            uint256 remainingEquity = accountBadDebt(s, equity);
            closeTaker(s, owner, posId, remainingEquity);
            burn = true;
            emit TakerClosed(posId, owner, 0, sr, funding, util);
            emit TakerLiquidated(posId, perpAmount, liqFeeAmt.toUint256());
        }

        // Liquidation fees are outgoing margin transfers, so insolvency socialization can haircut them.
        transferMargin(s, -liqFeeAmt.toInt128(), liquidationFeeRecipient);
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

        Snapshot memory snap = accrue(s, env);

        (int256 accruedFees, int256 funding, uint256 util) = takerFeesAccrued(s, taker, pos);
        int256 netMargin;
        unchecked {
            netMargin = pos.margin.toInt256() - accruedFees;
        }
        pos.lastCumlFundingX96 = s.cumls.fundingX96;
        taker = currentTaker(s);

        (uint256 val, int256 pnl) = valPnl(pos.delta, markPrice(env.modules.pricing, snap.spots, snap.emas));

        if (isHealthy(netMargin + pnl, val, pos.backstopMarginRatio)) revert NotLiquidatable();
        unchecked {
            pos.margin = (netMargin + marginIn.toInt256()).toUint256().toUint128();
        }
        if (!isHealthy(pos.margin.toInt256() + pnl, val, pos.liqMarginRatio)) revert MarginRatioTooLow();

        s.positions[posId] = pos;
        s.takers[posId] = taker;

        refreshRatesAndEmas(s, env, snap.spots, snap.emas);
        transferMargin(s, marginIn.toInt128(), address(this));
        emit TakerBackstopped(posId, marginIn, posRecipient, funding, util);
    }

    function touch(PerpStorage storage s, Env memory env) external {
        Snapshot memory snap = accrue(s, env);
        refreshRatesAndEmas(s, env, snap.spots, snap.emas);
    }

    function donate(PerpStorage storage s, uint128 amount) external {
        unchecked {
            s.feeFund.insurance += PerpAmmLogic.creditInsurance(s.solvencyState, amount).toUint80();
        }
        SafeTransferLib.safeTransferFrom(USDC, msg.sender, address(this), amount);
        emit Donated(msg.sender, amount, s.solvencyState.badDebt, s.feeFund.insurance);
    }

    function accrue(PerpStorage storage s, Env memory env) public returns (Snapshot memory snap) {
        Cumulatives memory cumls;
        (snap, cumls) = previewAccrue(s, env);
        s.cumls = cumls;
        emit CumulativesAccrued(cumls);
    }

    /// @dev View core of accrue: computes the snapshot and the cumulatives accrued to the current block in memory,
    /// without touching storage. accrue applies the result; previewPosition reads it to settle pending fees, so
    /// previews and write-path settlement share the same lazy-accrual math by construction.
    function previewAccrue(PerpStorage storage s, Env memory env)
        internal
        view
        returns (Snapshot memory snap, Cumulatives memory cumls)
    {
        (snap.tick, snap.sqrtAmmPrice, snap.spots.ammPrice) = PerpAmmLogic.poolState(env.poolId);
        snap.spots.index = env.modules.beacon.index().toUint128();

        Rates memory lastRates = s.rates;
        uint256 dt;
        unchecked {
            dt = block.timestamp - lastRates.lastTouch;
        }
        uint256 dtDays = dt.fullMulDiv(Q96, ONE_DAY);

        snap.emas = calcEmas(s.emas, snap.spots, env.emaWindow, dt);
        snap.markPrice = markPrice(env.modules.pricing, snap.spots, snap.emas);

        cumls = s.cumls;

        // Lazy accrual applies the previously cached rates to the full elapsed interval. Newly observed beacon/index
        // values affect EMAs, mark price, and the next cached funding rate, but do not split funding for this interval.
        int256 fundingAccrued = lastRates.fundingPerDay.sFullMulDiv(dtDays.toInt256(), WAD, false);
        unchecked {
            cumls.fundingX96 += fundingAccrued;
            cumls.fundingDivSqrtPX96 += fundingAccrued.sFullMulDiv(INT_Q96, snap.sqrtAmmPrice, false);
        }

        uint256 dtDaysMultMark = dtDays.fullMulDiv(lastRates.lastMark, Q96);
        uint256 longUtilFeesAccrued = lastRates.longUtilFeePerDay.mulWad(dtDaysMultMark);
        uint256 shortUtilFeesAccrued = lastRates.shortUtilFeePerDay.mulWad(dtDaysMultMark);

        unchecked {
            cumls.longUtilPaymentsX96 += longUtilFeesAccrued;
            cumls.shortUtilPaymentsX96 += shortUtilFeesAccrued;
        }

        unchecked {
            if (s.cap.long != 0) cumls.longUtilEarningsX96 += longUtilFeesAccrued.fullMulDiv(s.oi.long, s.cap.long);
            if (s.cap.short != 0) {
                cumls.shortUtilEarningsX96 += shortUtilFeesAccrued.fullMulDiv(s.oi.short, s.cap.short);
            }
        }
    }

    function refreshRatesAndEmas(
        PerpStorage storage s,
        Env memory env,
        PricePair memory newSpots,
        PricePair memory newEmas
    ) internal {
        Rates memory newRates;

        newRates.lastTouch = uint40(block.timestamp);
        s.emas = newEmas;
        newRates.lastMark = markPrice(env.modules.pricing, newSpots, s.emas);

        uint256 longUtil = s.cap.long == 0 ? type(uint24).max : s.oi.long.fullMulDiv(E6, s.cap.long);
        uint256 shortUtil = s.cap.short == 0 ? type(uint24).max : s.oi.short.fullMulDiv(E6, s.cap.short);

        (newRates.longUtilFeePerDay, newRates.shortUtilFeePerDay) = env.modules.fees.utilFees(longUtil, shortUtil);
        newRates.fundingPerDay = env.modules.funding.funding(newSpots, s.emas);

        s.rates = newRates;
        emit RatesAndEmasRefreshed(newRates, s.emas);
    }

    function calcEmas(PricePair memory prevEmas, PricePair memory spotObs, uint256 emaWindow, uint256 dt)
        internal
        pure
        returns (PricePair memory currEmas)
    {
        if (dt == 0) return prevEmas;

        uint256 alpha = (-dt.divWad(emaWindow).toInt256()).expWad().toUint256();
        unchecked {
            currEmas.ammPrice = ((prevEmas.ammPrice * alpha + spotObs.ammPrice * (WAD - alpha)) / WAD).toUint128();
            currEmas.index = ((prevEmas.index * alpha + spotObs.index * (WAD - alpha)) / WAD).toUint128();
        }
    }

    function checkMakerAmountLimits(int128 liqDelta, Delta delta, uint256 amt0Limit, uint256 amt1Limit) internal pure {
        if (liqDelta > 0) {
            if (delta.amount1().abs() > amt1Limit || delta.amount0().abs() > amt0Limit) revert MaxAmtExceeded();
        } else if (liqDelta < 0) {
            if (delta.amount1().abs() < amt1Limit || delta.amount0().abs() < amt0Limit) revert MinAmtUnmet();
        }
    }

    function checkTakerAmountLimits(Delta delta, uint256 amt1Limit) internal pure {
        if (delta.amount0() > 0) {
            if (delta.amount1().abs() > amt1Limit) revert MaxAmtExceeded();
            return;
        }
        if (delta.amount0() < 0) if (delta.amount1().abs() < amt1Limit) revert MinAmtUnmet();
    }

    function modifyLiq(uint256 posId, int24 tickLower, int24 tickUpper, int128 liquidityDelta)
        internal
        returns (Delta)
    {
        LiqParams memory params = LiqParams(tickLower, tickUpper, liquidityDelta, bytes32(posId));
        bytes memory encodedDelta = POOL_MANAGER.unlock(abi.encode(MODIFY_LIQUIDITY, abi.encode(params)));
        (Delta totalDelta, Delta feeDelta) = abi.decode(encodedDelta, (Delta, Delta));

        return totalDelta - feeDelta;
    }

    function isHealthy(int256 equity, uint256 posVal, uint24 refMr) internal pure returns (bool) {
        unchecked {
            return (equity <= 0 ? 0 : equity.toUint256().fullMulDiv(E6, posVal == 0 ? 1 : posVal)) >= refMr;
        }
    }

    function healthImproved(int256 equityBefore, uint256 valBefore, int256 equityAfter, uint256 valAfter)
        internal
        pure
        returns (bool)
    {
        unchecked {
            uint256 healthBefore =
                equityBefore <= 0 ? 0 : equityBefore.toUint256().fullMulDiv(E6, valBefore == 0 ? 1 : valBefore);
            uint256 healthAfter =
                equityAfter <= 0 ? 0 : equityAfter.toUint256().fullMulDiv(E6, valAfter == 0 ? 1 : valAfter);
            return healthAfter > healthBefore;
        }
    }

    function calcCapacity(uint160 sqrtAmmPrice, uint160 sqrtPriceLower, uint160 sqrtPriceUpper, uint128 liquidity)
        internal
        pure
        returns (Capacity memory cap)
    {
        (uint256 longX64, uint256 shortX64) = calcCapacityX64(sqrtAmmPrice, sqrtPriceLower, sqrtPriceUpper, liquidity);
        cap.long = (longX64 >> 64).toUint128();
        cap.short = (shortX64 >> 64).toUint128();
    }

    /// @dev calcCapacity at X64 sub-atom precision. The whole-atom part (>> 64) matches the floored
    /// uint128 capacity exactly; the fraction is carried in the maker's capacity remainders so
    /// liquidity round trips conserve capacity.
    function calcCapacityX64(uint160 sqrtAmmPrice, uint160 sqrtPriceLower, uint160 sqrtPriceUpper, uint128 liquidity)
        internal
        pure
        returns (uint256 longX64, uint256 shortX64)
    {
        if (sqrtAmmPrice <= sqrtPriceLower) {
            longX64 = getAmount0X64(sqrtPriceLower, sqrtPriceUpper, liquidity);
        } else if (sqrtAmmPrice < sqrtPriceUpper) {
            longX64 = getAmount0X64(sqrtAmmPrice, sqrtPriceUpper, liquidity);
            shortX64 = getAmount0X64(sqrtPriceLower, sqrtAmmPrice, liquidity);
        } else {
            shortX64 = getAmount0X64(sqrtPriceLower, sqrtPriceUpper, liquidity);
        }
    }

    /// @dev LiquidityAmounts.getAmount0ForLiquidity at X64 precision. Mirrors the v4 formula
    /// (mulDiv(liquidity << 96, sqrtB - sqrtA, sqrtB) / sqrtA) with the final division carried out
    /// at X64, so (result >> 64) equals the v4 floored amount exactly.
    function getAmount0X64(uint160 sqrtPriceAX96, uint160 sqrtPriceBX96, uint128 liquidity)
        internal
        pure
        returns (uint256)
    {
        uint256 intermediate = (uint256(liquidity) << 96).fullMulDiv(sqrtPriceBX96 - sqrtPriceAX96, sqrtPriceBX96);
        return intermediate.fullMulDiv(1 << 64, sqrtPriceAX96);
    }

    /// @dev Credits an X64 capacity increment to the maker, carrying sub-atom remainders, and
    /// returns the whole-atom capacity added (including remainder carry) for the global update.
    function creditCapacityX64(Maker memory maker, uint256 longX64, uint256 shortX64)
        internal
        pure
        returns (Capacity memory added)
    {
        unchecked {
            uint256 longTotal = longX64 + maker.capacityLongRemX64;
            uint256 shortTotal = shortX64 + maker.capacityShortRemX64;
            added.long = (longTotal >> 64).toUint128();
            added.short = (shortTotal >> 64).toUint128();
            maker.capacityLongRemX64 = uint64(longTotal);
            maker.capacityShortRemX64 = uint64(shortTotal);
            maker.capacity.long += added.long;
            maker.capacity.short += added.short;
        }
    }

    /// @dev Prorates the maker's capacity (including sub-atom remainders) for a liquidity removal
    /// and returns the whole-atom capacity removed for the global update. The remaining capacity is
    /// floored at X64 granularity, so the removed side keeps the conservative rounding direction
    /// while remove/add round trips conserve whole-atom capacity.
    function prorateCapacityX64(Maker memory maker, uint128 removedLiquidity, uint128 oldLiquidity)
        internal
        pure
        returns (Capacity memory removed)
    {
        if (removedLiquidity == oldLiquidity) {
            removed = maker.capacity;
            maker.capacity = Capacity(0, 0);
            maker.capacityLongRemX64 = 0;
            maker.capacityShortRemX64 = 0;
            return removed;
        }

        uint128 remainingLiquidity;
        unchecked {
            remainingLiquidity = oldLiquidity - removedLiquidity;
        }
        uint256 longRemaining = ((uint256(maker.capacity.long) << 64) | maker.capacityLongRemX64)
        .fullMulDiv(remainingLiquidity, oldLiquidity);
        uint256 shortRemaining = ((uint256(maker.capacity.short) << 64) | maker.capacityShortRemX64)
        .fullMulDiv(remainingLiquidity, oldLiquidity);

        unchecked {
            removed.long = maker.capacity.long - uint128(longRemaining >> 64);
            removed.short = maker.capacity.short - uint128(shortRemaining >> 64);
            maker.capacity.long = uint128(longRemaining >> 64);
            maker.capacity.short = uint128(shortRemaining >> 64);
            maker.capacityLongRemX64 = uint64(longRemaining);
            maker.capacityShortRemX64 = uint64(shortRemaining);
        }
    }

    /// @dev Rejects liquidity additions whose recorded capacity increment floors to zero on both sides. Such
    /// "shadow" liquidity would earn LP fees from taker volume while being invisible to utilization accounting.
    /// Out-of-range or near-bound positions legitimately have one zero side, so only both-zero is rejected.
    function checkCapacityIncrement(Capacity memory cap) internal pure {
        if (cap.long == 0 && cap.short == 0) revert ZeroCapacity();
    }

    function checkUtilization(OpenInterest memory oi, Capacity memory cap) internal pure {
        if (oi.long > cap.long) revert LongUtilizationExceeded();
        if (oi.short > cap.short) revert ShortUtilizationExceeded();
    }

    function applyTakerSwapState(
        PerpStorage storage s,
        Env memory env,
        Snapshot memory snap,
        int128 oldPerpDelta,
        int128 newPerpDelta,
        SwapResult memory sr
    ) internal returns (PricePair memory newSpots) {
        updateOpenInterest(s, oldPerpDelta, newPerpDelta);
        newSpots = PricePair(uint128(sr.ammPrice), snap.spots.index);
        refreshRatesAndEmas(s, env, newSpots, snap.emas);
    }

    function removeSwapFeesFromMargin(PerpStorage storage s, SwapResult memory sr) internal {
        // Only fees that became live fee-fund claims leave the margin-backing pool; the portion
        // that repaid bad debt stays in the system. Checked so an accounting gap reverts
        // instead of wrapping totalMargin, which is the loss-socialization denominator.
        uint256 feeAmt = sr.feeFundFeeAmt;
        if (feeAmt == 0) return;
        s.solvencyState.totalMargin -= feeAmt.toUint128();
        // openTaker removes fees after its MarginTransferred, so consumers need this follow-up to
        // reconstruct the final totalMargin of the transaction
        emit SwapFeesRemovedFromMargin(feeAmt, s.solvencyState.totalMargin);
    }

    function updateOpenInterest(PerpStorage storage s, int128 oldPerpDelta, int128 newPerpDelta) internal {
        OpenInterest memory openInterest = nextOpenInterest(s.oi, oldPerpDelta, newPerpDelta);

        checkUtilization(openInterest, s.cap);
        s.oi = openInterest;
        emit OpenInterestUpdated(openInterest);
    }

    function nextOpenInterest(OpenInterest memory oi, int256 oldPerpDelta, int256 newPerpDelta)
        internal
        pure
        returns (OpenInterest memory)
    {
        unchecked {
            if (oldPerpDelta > 0) oi.long -= oldPerpDelta.abs().toUint128();
            else if (oldPerpDelta < 0) oi.short -= oldPerpDelta.abs().toUint128();

            if (newPerpDelta > 0) oi.long += newPerpDelta.abs().toUint128();
            else if (newPerpDelta < 0) oi.short += newPerpDelta.abs().toUint128();
        }
        return oi;
    }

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
            emit BadDebtAccounted(badDebt, badDebt, s.feeFund.insurance, s.solvencyState.badDebt);
            return 0;
        }

        uint256 uncovered;
        unchecked {
            // `badDebt > insurance` is guaranteed by the early return above, so this cannot underflow.
            uncovered = badDebt - insurance;
        }
        // Accumulate with checked arithmetic so the running total can never silently wrap a uint128 (L-01):
        // `toUint128()` caps a single event and the checked `+=` caps the cumulative total. A revert at the
        // uint128 ceiling is strictly safer than a wrap, which would under-haircut later withdrawals.
        s.solvencyState.badDebt += uncovered.toUint128();
        emit BadDebtAccounted(badDebt, insurance, 0, s.solvencyState.badDebt);
    }

    function closeTaker(PerpStorage storage s, address equityRecipient, uint256 posId, uint256 equity) internal {
        transferMargin(s, -equity.toInt128(), equityRecipient);
        delete s.positions[posId];
        delete s.takers[posId];
    }

    function valPnl(Delta delta, uint160 sqrtAmmP, uint160 sqrtPriceL, uint160 sqrtPriceU, uint128 liq, uint256 markP)
        internal
        pure
        returns (uint256 posVal, int256 unrealizedPnl)
    {
        (uint256 perps, uint256 usd) = LiqAmts.getAmountsForLiquidity(sqrtAmmP, sqrtPriceL, sqrtPriceU, liq);

        uint256 liquidityVal;
        uint256 residualPerps;
        int256 residualVal;
        unchecked {
            liquidityVal = perps.fullMulDivN(markP, Q96_RES) + usd;
            residualVal = delta.amount0().sFullMulDiv(markP.toInt256(), Q96, false) + delta.amount1();
            // Count directional perp balance not covered by the remaining liquidity in the health denominator.
            residualPerps = delta.amount0() < 0 ? delta.amount0().abs().zeroFloorSub(perps) : delta.amount0().abs();
        }
        posVal = liquidityVal + residualPerps.fullMulDiv(markP, Q96);
        unchecked {
            unrealizedPnl = liquidityVal.toInt256() + residualVal;
        }
    }

    function valPnl(Delta delta, uint256 markP) internal pure returns (uint256 posVal, int256 unrealizedPnl) {
        int256 perpVal = delta.amount0().sFullMulDiv(markP.toInt256(), Q96, false);
        posVal = perpVal.abs();
        unchecked {
            unrealizedPnl = perpVal + delta.amount1();
        }
    }

    function makerFeesAccrued(
        PerpStorage storage s,
        Position memory pos,
        Maker memory maker,
        MakerFunding memory makerFunding,
        uint160 sqrtPriceL,
        uint160 sqrtPriceU
    ) internal view returns (MakerTimeFees memory timeFees) {
        return makerFeesAccrued(s.cumls, pos, maker, makerFunding, sqrtPriceL, sqrtPriceU);
    }

    /// @dev Memory-cumulatives variant shared with previewPosition, which settles against cumulatives accrued in
    /// memory by previewAccrue rather than storage.
    function makerFeesAccrued(
        Cumulatives memory cumls,
        Position memory pos,
        Maker memory maker,
        MakerFunding memory makerFunding,
        uint160 sqrtPriceL,
        uint160 sqrtPriceU
    ) internal pure returns (MakerTimeFees memory timeFees) {
        int256 baseFunding = pos.delta.amount0().sFullMulDiv(cumls.fundingX96 - pos.lastCumlFundingX96, Q96, true);

        int256 perpAmtBelow = LiqAmts.getAmount0ForLiquidity(sqrtPriceL, sqrtPriceU, maker.liquidity).toInt256();
        int256 fundingBelow =
            perpAmtBelow.sFullMulDiv(makerFunding.belowX96 - maker.lastCumlFunding.belowX96, Q96, true);

        int256 fundingDivSqrtAmmPriceX96 =
            makerFunding.divSqrtPriceWithinX96 - maker.lastCumlFunding.divSqrtPriceWithinX96;
        int256 deltaCumlFundingWithinX96 = makerFunding.withinX96 - maker.lastCumlFunding.withinX96;
        int256 fundingDivSqrtUpperX96 = deltaCumlFundingWithinX96.sFullMulDiv(INT_Q96, sqrtPriceU, false);
        int256 fundingWithin =
            maker.liquidity.toInt256().sFullMulDiv(fundingDivSqrtAmmPriceX96 - fundingDivSqrtUpperX96, Q96, true);

        unchecked {
            timeFees.funding = baseFunding + fundingBelow + fundingWithin;
        }

        timeFees.longUtil =
            maker.capacity.long.fullMulDiv(cumls.longUtilEarningsX96 - maker.lastLongUtilEarningsX96, Q96);
        timeFees.shortUtil =
            maker.capacity.short.fullMulDiv(cumls.shortUtilEarningsX96 - maker.lastShortUtilEarningsX96, Q96);

        unchecked {
            timeFees.total = timeFees.funding - (timeFees.longUtil + timeFees.shortUtil).toInt256();
        }
    }

    function takerFeesAccrued(PerpStorage storage s, Taker memory taker, Position memory pos)
        internal
        view
        returns (int256 total, int256 funding, uint256 util)
    {
        return takerFeesAccrued(s.cumls, taker, pos);
    }

    /// @dev Memory-cumulatives variant shared with previewPosition (see makerFeesAccrued).
    function takerFeesAccrued(Cumulatives memory cumls, Taker memory taker, Position memory pos)
        internal
        pure
        returns (int256 total, int256 funding, uint256 util)
    {
        int256 perpDelta = pos.delta.amount0();
        funding = perpDelta.sFullMulDiv(cumls.fundingX96 - pos.lastCumlFundingX96, Q96, true);
        if (perpDelta > 0) {
            util = perpDelta.abs().fullMulDivUp(cumls.longUtilPaymentsX96 - taker.lastLongUtilPaymentsX96, Q96);
        } else if (perpDelta < 0) {
            util = perpDelta.abs().fullMulDivUp(cumls.shortUtilPaymentsX96 - taker.lastShortUtilPaymentsX96, Q96);
        }

        unchecked {
            total = funding + util.toInt256();
        }
    }

    function makerLpFeesAccrued(Maker memory maker, uint256 lpFeeGrowthInsideX128) internal pure returns (uint256) {
        unchecked {
            return (lpFeeGrowthInsideX128 - maker.lastLpFeeGrowthInsideX128).fullMulDiv(maker.liquidity, Q128);
        }
    }

    function isTickInitialized(PoolId poolId, int24 tick) internal view returns (bool) {
        (uint128 tickLowerLiquidityGrossBefore,,,) = StateLibrary.getTickInfo(POOL_MANAGER, poolId, tick);
        return tickLowerLiquidityGrossBefore > 0;
    }

    function initTick(PerpStorage storage s, int24 tick, int24 currentTick) internal {
        if (tick <= currentTick) {
            s.ticks[tick].cumlFundingOppX96 = s.cumls.fundingX96;
            s.ticks[tick].cumlFundingDivSqrtPOppX96 = s.cumls.fundingDivSqrtPX96;
            s.ticks[tick].lpFeeGrowthOutsideX128 = s.cumls.lpFeeGrowthGlobalX128;
        }

        emit TickInitialized(tick, s.ticks[tick].cumlFundingOppX96, s.ticks[tick].cumlFundingDivSqrtPOppX96);
    }

    function deleteTicks(PerpStorage storage s, PoolId poolId, int24 tickA, int24 tickB) internal {
        if (!isTickInitialized(poolId, tickA)) {
            delete s.ticks[tickA];
            emit TickDeleted(tickA);
        }

        if (!isTickInitialized(poolId, tickB)) {
            delete s.ticks[tickB];
            emit TickDeleted(tickB);
        }
    }

    function lpFeeGrowthInside(PerpStorage storage s, int24 lowerTick, int24 upperTick, int24 currentTick)
        internal
        view
        returns (uint256 feeGrowthInsideX128)
    {
        uint256 feeGrowthGlobalX128 = s.cumls.lpFeeGrowthGlobalX128;
        uint256 lowerFeeGrowthOutsideX128 = s.ticks[lowerTick].lpFeeGrowthOutsideX128;
        uint256 upperFeeGrowthOutsideX128 = s.ticks[upperTick].lpFeeGrowthOutsideX128;

        unchecked {
            uint256 feeGrowthBelowX128 =
                currentTick >= lowerTick ? lowerFeeGrowthOutsideX128 : feeGrowthGlobalX128 - lowerFeeGrowthOutsideX128;
            uint256 feeGrowthAboveX128 =
                currentTick < upperTick ? upperFeeGrowthOutsideX128 : feeGrowthGlobalX128 - upperFeeGrowthOutsideX128;

            feeGrowthInsideX128 = feeGrowthGlobalX128 - feeGrowthBelowX128 - feeGrowthAboveX128;
        }
    }

    function makerCumlFunding(PerpStorage storage s, int24 lowerTick, int24 upperTick, int24 currentTick)
        internal
        view
        returns (MakerFunding memory makerFunding)
    {
        return makerCumlFunding(s, s.cumls, lowerTick, upperTick, currentTick);
    }

    /// @dev Memory-cumulatives variant shared with previewPosition (see makerFeesAccrued). Tick checkpoints are
    /// unaffected by lazy accrual, so they are always read from storage.
    function makerCumlFunding(
        PerpStorage storage s,
        Cumulatives memory cumls,
        int24 lowerTick,
        int24 upperTick,
        int24 currentTick
    ) internal view returns (MakerFunding memory makerFunding) {
        TickInfo storage tickLower = s.ticks[lowerTick];
        TickInfo storage tickUpper = s.ticks[upperTick];

        int256 cumlFundingDivSqrtPBelowLowerX96;
        int256 cumlFundingBelowUpperX96;
        int256 cumlFundingDivSqrtPBelowUpperX96;

        if (currentTick >= lowerTick) {
            makerFunding.belowX96 = tickLower.cumlFundingOppX96;
            cumlFundingDivSqrtPBelowLowerX96 = tickLower.cumlFundingDivSqrtPOppX96;
        } else {
            unchecked {
                makerFunding.belowX96 = cumls.fundingX96 - tickLower.cumlFundingOppX96;
                cumlFundingDivSqrtPBelowLowerX96 = cumls.fundingDivSqrtPX96 - tickLower.cumlFundingDivSqrtPOppX96;
            }
        }

        if (currentTick >= upperTick) {
            cumlFundingBelowUpperX96 = tickUpper.cumlFundingOppX96;
            cumlFundingDivSqrtPBelowUpperX96 = tickUpper.cumlFundingDivSqrtPOppX96;
        } else {
            unchecked {
                cumlFundingBelowUpperX96 = cumls.fundingX96 - tickUpper.cumlFundingOppX96;
                cumlFundingDivSqrtPBelowUpperX96 = cumls.fundingDivSqrtPX96 - tickUpper.cumlFundingDivSqrtPOppX96;
            }
        }

        unchecked {
            makerFunding.withinX96 = cumlFundingBelowUpperX96 - makerFunding.belowX96;
            makerFunding.divSqrtPriceWithinX96 = cumlFundingDivSqrtPBelowUpperX96 - cumlFundingDivSqrtPBelowLowerX96;
        }
    }

    function currentTaker(PerpStorage storage s) internal view returns (Taker memory) {
        return Taker(s.cumls.longUtilPaymentsX96, s.cumls.shortUtilPaymentsX96);
    }

    function markPrice(IPricing pricing, PricePair memory spots, PricePair memory emas)
        internal
        view
        returns (uint256)
    {
        return pricing.fairPrice(spots.ammPrice, spots.index, emas.ammPrice, emas.index);
    }

    function updateCapacity(PerpStorage storage s, Capacity memory cap, bool add) internal {
        Capacity memory nextCapacity = s.cap;
        unchecked {
            if (add) {
                nextCapacity.long += cap.long;
                nextCapacity.short += cap.short;
            } else {
                nextCapacity.long -= cap.long;
                nextCapacity.short -= cap.short;
            }
        }
        s.cap = nextCapacity;

        checkUtilization(s.oi, nextCapacity);
        emit CapacityUpdated(nextCapacity);
    }

    function transferMargin(PerpStorage storage s, int128 marginDelta, address to) internal {
        if (marginDelta > 0) {
            SafeTransferLib.safeTransferFrom(USDC, msg.sender, address(this), marginDelta.abs());
            s.solvencyState.totalMargin += uint128(marginDelta);
        } else if (marginDelta < 0) {
            // Payouts are socialized while bad debt exists: the recipient gets the post-haircut
            // amount and the haircut extinguishes bad debt. Only the USDC that actually left the
            // pool exits totalMargin; the retained haircut still backs claims counted there.
            uint256 payout = PerpAmmLogic.socializeLoss(s.solvencyState, marginDelta.abs());
            SafeTransferLib.safeTransfer(USDC, to, payout);
            s.solvencyState.totalMargin -= payout.toUint128();
        }
        emit MarginTransferred(marginDelta, s.solvencyState.totalMargin);
    }
}
