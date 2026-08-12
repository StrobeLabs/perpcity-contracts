// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import "./Errors.sol";
import "./Events.sol";
import "./Constants.sol";
import "./Structs.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {BitMath} from "@uniswap/v4-core/src/libraries/BitMath.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {TickBitmap} from "@uniswap/v4-core/src/libraries/TickBitmap.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SignedFixedPointMathLib} from "./SignedFixedPointMathLib.sol";
import {BalanceDelta as Delta, toBalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {LiquidityAmounts as LiqAmts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {ModifyLiquidityParams as LiqParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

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
/// liquidation threshold, and receives the NFT from Perp.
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

        (Delta delta,) = modifyLiq(posId, p.tickLower, p.tickUpper, p.liquidity.toInt128());
        checkMakerAmountLimits(p.liquidity.toInt128(), delta, p.maxAmt0In, p.maxAmt1In);

        uint160 sqrtPl = TickMath.getSqrtPriceAtTick(p.tickLower);
        uint160 sqrtPu = TickMath.getSqrtPriceAtTick(p.tickUpper);

        Capacity memory cap = calcCapacity(snap.sqrtAmmPrice, sqrtPl, sqrtPu, p.liquidity);
        updateCapacity(s, cap, true);

        (uint24 initMr, uint24 liqMr, uint24 backstopMr) = env.modules.marginRatios.makerMarginRatios();
        s.positions[posId] = Position(delta, p.margin, liqMr, backstopMr, s.cumls.fundingX96);

        s.makers[posId] = Maker({
            tickLower: p.tickLower,
            tickUpper: p.tickUpper,
            liquidity: p.liquidity,
            lastLongUtilEarningsX96: s.cumls.longUtilEarningsX96,
            lastShortUtilEarningsX96: s.cumls.shortUtilEarningsX96,
            capacity: cap,
            lastCumlFunding: makerCumlFunding(s, s.cumls, p.tickLower, p.tickUpper, snap.tick)
        });

        (uint256 val, int256 pnl) = valPnl(delta, snap.sqrtAmmPrice, sqrtPl, sqrtPu, p.liquidity, snap.markPrice);
        if (!isHealthy(p.margin.toInt256() + pnl, val, initMr)) revert MarginRatioTooLow();

        refreshRatesAndEmas(s, env, snap.spots);
        transferMargin(s, p.margin.toInt128(), address(this));
        emit MakerOpened(posId);
    }

    function adjustMaker(PerpStorage storage s, Env memory env, AdjustMakerParams calldata p)
        external
        returns (bool burn)
    {
        Position memory pos = s.positions[p.posId];
        Maker memory maker = s.makers[p.posId];

        Snapshot memory snap = accrue(s, env);
        uint128 oldLiquidity = maker.liquidity;
        Capacity memory oldCapacity = maker.capacity;

        (Delta delta, uint256 lpFees) = modifyLiq(p.posId, maker.tickLower, maker.tickUpper, p.liquidityDelta);
        checkMakerAmountLimits(p.liquidityDelta, delta, p.amt0Limit, p.amt1Limit);

        uint160 sqrtPl = TickMath.getSqrtPriceAtTick(maker.tickLower);
        uint160 sqrtPu = TickMath.getSqrtPriceAtTick(maker.tickUpper);

        MakerFunding memory makerFunding = makerCumlFunding(s, s.cumls, maker.tickLower, maker.tickUpper, snap.tick);
        MakerTimeFees memory timeFees = makerFeesAccrued(s.cumls, pos, maker, makerFunding, sqrtPl, sqrtPu);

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

        Capacity memory cap;
        if (p.liquidityDelta > 0) {
            cap = calcCapacity(snap.sqrtAmmPrice, sqrtPl, sqrtPu, p.liquidityDelta.abs().toUint128());
            updateCapacity(s, cap, true);
        } else if (p.liquidityDelta < 0) {
            uint128 removedLiquidity = p.liquidityDelta.abs().toUint128();
            cap = proratedCapacity(oldCapacity, removedLiquidity, oldLiquidity);
            updateCapacity(s, cap, false);
        }

        if (p.marginDelta < 0 && pos.margin.toInt256() < INT_MIN_OPENING_MARGIN) revert MarginTooLow();
        transferMargin(s, p.marginDelta, msg.sender);

        if (maker.liquidity != 0) {
            (uint256 val, int256 pnl) =
                valPnl(pos.delta, snap.sqrtAmmPrice, sqrtPl, sqrtPu, maker.liquidity, snap.markPrice);
            if (!isHealthy(pos.margin.toInt256() + pnl, val, pos.liqMarginRatio)) revert MarginRatioTooLow();

            if (p.liquidityDelta > 0) {
                unchecked {
                    maker.capacity.long = oldCapacity.long + cap.long;
                    maker.capacity.short = oldCapacity.short + cap.short;
                }
            } else {
                unchecked {
                    maker.capacity.long = oldCapacity.long - cap.long;
                    maker.capacity.short = oldCapacity.short - cap.short;
                }
            }

            s.positions[p.posId] = pos;
            s.makers[p.posId] = maker;
            emit MakerAdjusted(p.posId, timeFees.funding, timeFees.longUtil, timeFees.shortUtil, lpFees);
        } else {
            int256 equity;
            unchecked {
                equity = pos.margin.toInt256() + pos.delta.amount1();
            }
            if (equity < 0) revert NegativeMargin();
            pos.margin = equity.toUint256().toUint128();
            pos.delta = toBalanceDelta(pos.delta.amount0(), 0);

            deleteTicks(s, env.poolId, maker.tickLower, maker.tickUpper);

            if (pos.delta.amount0() != 0) {
                (uint256 val, int256 pnl) = valPnl(pos.delta, snap.markPrice);
                (, pos.liqMarginRatio, pos.backstopMarginRatio) = env.modules.marginRatios.takerMarginRatios();
                if (!isHealthy(pos.margin.toInt256() + pnl, val, pos.liqMarginRatio)) revert MarginRatioTooLow();

                Taker memory taker = currentTaker(s);

                s.positions[p.posId] = pos;
                s.takers[p.posId] = taker;
                updateOpenInterest(s, 0, pos.delta.amount0());
                emit MakerConverted(p.posId, timeFees.funding, timeFees.longUtil, timeFees.shortUtil, lpFees);
            } else {
                transferMargin(s, -(pos.margin.toInt128() + pos.delta.amount1()), msg.sender);
                burn = true;
                emit MakerClosed(p.posId, timeFees.funding, timeFees.longUtil, timeFees.shortUtil, lpFees);
                delete s.positions[p.posId];
            }

            delete s.makers[p.posId];
        }

        refreshRatesAndEmas(s, env, snap.spots);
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

        (uint256 val, int256 pnl) =
            valPnl(pos.delta, snap.sqrtAmmPrice, sqrtPl, sqrtPu, maker.liquidity, snap.markPrice);
        MakerFunding memory makerFunding = makerCumlFunding(s, s.cumls, maker.tickLower, maker.tickUpper, snap.tick);
        MakerTimeFees memory timeFees = makerFeesAccrued(s.cumls, pos, maker, makerFunding, sqrtPl, sqrtPu);

        (Delta delta, uint256 lpFees) = modifyLiq(posId, maker.tickLower, maker.tickUpper, -liquidityAmount.toInt128());

        int256 marginBeforeLiqFee;
        unchecked {
            marginBeforeLiqFee = pos.margin.toInt256() + lpFees.toInt256() - timeFees.total;
        }
        pos.delta = pos.delta + delta;
        pos.lastCumlFundingX96 = s.cumls.fundingX96;

        Capacity memory cap = proratedCapacity(maker.capacity, liquidityAmount, oldLiquidity);
        updateCapacity(s, cap, false);

        if (isHealthy(marginBeforeLiqFee + pnl, val, pos.liqMarginRatio)) revert NotLiquidatable();

        int256 liqFeeAmt =
            val.fullMulDiv(liquidityAmount, oldLiquidity).fullMulDiv(env.modules.fees.liqFee(), E6).toInt256();
        int256 netMargin;
        unchecked {
            netMargin = marginBeforeLiqFee - liqFeeAmt;
        }

        unchecked {
            maker.liquidity = oldLiquidity - liquidityAmount;
        }
        maker.lastCumlFunding = makerFunding;
        maker.lastLongUtilEarningsX96 = s.cumls.longUtilEarningsX96;
        maker.lastShortUtilEarningsX96 = s.cumls.shortUtilEarningsX96;

        if (maker.liquidity != 0) {
            if (netMargin < 0) revert NegativeMargin();
            pos.margin = netMargin.toUint256().toUint128();
            unchecked {
                maker.capacity.long -= cap.long;
                maker.capacity.short -= cap.short;
            }
            s.positions[posId] = pos;
            s.makers[posId] = maker;
            emit MakerAdjusted(posId, timeFees.funding, timeFees.longUtil, timeFees.shortUtil, lpFees);
            emitMakerLiquidated(posId, liquidityAmount, liqFeeAmt);
        } else {
            int256 equity;
            unchecked {
                equity = netMargin + pos.delta.amount1();
            }
            uint256 remainingEquity = accountBadDebt(s, equity);
            pos.margin = remainingEquity.toUint128();
            pos.delta = toBalanceDelta(pos.delta.amount0(), 0);

            deleteTicks(s, env.poolId, maker.tickLower, maker.tickUpper);

            if (pos.delta.amount0() != 0) {
                (, pos.liqMarginRatio, pos.backstopMarginRatio) = env.modules.marginRatios.takerMarginRatios();
                s.positions[posId] = pos;
                Taker memory taker = currentTaker(s);
                s.takers[posId] = taker;
                updateOpenInterest(s, 0, pos.delta.amount0());
                emit MakerConverted(posId, timeFees.funding, timeFees.longUtil, timeFees.shortUtil, lpFees);
                emitMakerLiquidated(posId, liquidityAmount, liqFeeAmt);
            } else {
                transferMargin(s, -(pos.margin.toInt128() + pos.delta.amount1()), owner);
                burn = true;
                emit MakerClosed(posId, timeFees.funding, timeFees.longUtil, timeFees.shortUtil, lpFees);
                emitMakerLiquidated(posId, liquidityAmount, liqFeeAmt);
                delete s.positions[posId];
            }

            delete s.makers[posId];
        }

        refreshRatesAndEmas(s, env, snap.spots);
        transferMargin(s, -liqFeeAmt.toInt128(), liquidationFeeRecipient);
    }

    function backstopMaker(PerpStorage storage s, Env memory env, uint256 posId, uint128 marginIn, address posRecipient)
        external
    {
        Position memory pos = s.positions[posId];
        Maker memory maker = s.makers[posId];

        Snapshot memory snap = accrue(s, env);

        uint160 sqrtPl = TickMath.getSqrtPriceAtTick(maker.tickLower);
        uint160 sqrtPu = TickMath.getSqrtPriceAtTick(maker.tickUpper);

        MakerFunding memory makerFunding = makerCumlFunding(s, s.cumls, maker.tickLower, maker.tickUpper, snap.tick);
        MakerTimeFees memory timeFees = makerFeesAccrued(s.cumls, pos, maker, makerFunding, sqrtPl, sqrtPu);
        (, uint256 lpFees) = modifyLiq(posId, maker.tickLower, maker.tickUpper, 0);

        int256 marginBefore;
        unchecked {
            marginBefore = pos.margin.toInt256() + lpFees.toInt256() - timeFees.total;
            pos.margin = (marginBefore + marginIn.toInt256()).toUint256().toUint128();
        }
        pos.lastCumlFundingX96 = s.cumls.fundingX96;

        maker.lastCumlFunding = makerFunding;
        maker.lastLongUtilEarningsX96 = s.cumls.longUtilEarningsX96;
        maker.lastShortUtilEarningsX96 = s.cumls.shortUtilEarningsX96;

        uint256 mark = markPrice(env.modules.pricing, snap.spots, snap.emas);
        (uint256 val, int256 pnl) = valPnl(pos.delta, snap.sqrtAmmPrice, sqrtPl, sqrtPu, maker.liquidity, mark);

        if (isHealthy(marginBefore + pnl, val, pos.backstopMarginRatio)) revert NotLiquidatable();
        if (!isHealthy(pos.margin.toInt256() + pnl, val, pos.liqMarginRatio)) revert MarginRatioTooLow();

        s.positions[posId] = pos;
        s.makers[posId] = maker;

        refreshRatesAndEmas(s, env, snap.spots);
        transferMargin(s, marginIn.toInt128(), address(this));
        emit MakerBackstopped(
            posId, marginIn, posRecipient, timeFees.funding, timeFees.longUtil, timeFees.shortUtil, lpFees
        );
    }

    function openTaker(PerpStorage storage s, Env memory env, uint256 posId, OpenTakerParams calldata p) external {
        if (p.margin < MIN_OPENING_MARGIN) revert MarginTooLow();
        if (p.perpDelta == 0) revert ZeroDelta();

        // A new taker open fills p.perpDelta exactly (swap reverts otherwise), and neither accrual nor the swap change
        // capacity, so the post-open utilization is knowable up front. Check it before the swap so a capacity-exceeding
        // open reverts early instead of paying the full swap path. updateOpenInterest re-checks authoritatively below.
        checkOpenTakerUtilization(s, p.perpDelta);

        Snapshot memory snap = accrue(s, env);

        SwapResult memory sr = swap(s, env, p.perpDelta, snap);
        checkTakerAmountLimits(sr.delta, p.amt1Limit);

        PricePair memory newSpots = applyTakerSwapState(s, env, snap, 0, sr.delta.amount0(), sr);

        int256 netMargin;
        unchecked {
            netMargin = p.margin.toInt256() - sr.totalFeeAmt;
        }
        if (netMargin < INT_MIN_OPENING_MARGIN) revert MarginTooLow();
        (uint24 initMr, uint24 liquidationMr, uint24 backstopMr) = env.modules.marginRatios.takerMarginRatios();

        s.positions[posId] =
            Position(sr.delta, netMargin.toUint256().toUint128(), liquidationMr, backstopMr, s.cumls.fundingX96);
        s.takers[posId] = currentTaker(s);

        (uint256 val, int256 pnl) = valPnl(sr.delta, markPrice(env.modules.pricing, newSpots, s.emas));
        if (!isHealthy(netMargin + pnl, val, initMr)) revert MarginRatioTooLow();

        transferMargin(s, p.margin.toInt128(), address(this));
        removeSwapFeesFromMargin(s, sr);
        emit TakerOpened(posId, sr);
    }

    function adjustTaker(PerpStorage storage s, Env memory env, AdjustTakerParams calldata p)
        external
        returns (bool burn)
    {
        Position memory pos = s.positions[p.posId];
        Taker memory taker = s.takers[p.posId];

        Snapshot memory snap = accrue(s, env);

        SwapResult memory sr = swap(s, env, p.perpDelta, snap);
        checkTakerAmountLimits(sr.delta, p.amt1Limit);

        Delta netDelta = pos.delta + sr.delta;
        PricePair memory newSpots = applyTakerSwapState(s, env, snap, pos.delta.amount0(), netDelta.amount0(), sr);

        (int256 accruedFees, int256 funding, uint256 util) = takerFeesAccrued(s.cumls, taker, pos);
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
            if (!isHealthy(netMargin + pnl, val, pos.liqMarginRatio)) revert MarginRatioTooLow();

            s.positions[p.posId] = pos;
            s.takers[p.posId] = taker;
            emit TakerAdjusted(p.posId, sr, funding, util);
        } else {
            int256 equity;
            unchecked {
                equity = netMargin + netDelta.amount1();
            }
            if (equity < 0) revert NegativeEquity();
            closeTaker(s, msg.sender, p.posId, equity.toUint256());
            burn = true;
            emit TakerClosed(p.posId, sr, funding, util);
        }
    }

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

        (uint256 val, int256 pnl) = valPnl(pos.delta, snap.markPrice);
        (int256 accruedFees, int256 funding, uint256 util) = takerFeesAccrued(s.cumls, taker, pos);
        int256 settledMargin;
        unchecked {
            settledMargin = pos.margin.toInt256() - accruedFees;
        }
        if (isHealthy(settledMargin + pnl, val, pos.liqMarginRatio)) revert NotLiquidatable();

        int256 perpDelta = oldPerpDelta > 0 ? -perpAmount.toInt256() : perpAmount.toInt256();
        SwapResult memory sr = swap(s, env, perpDelta, snap);

        Delta netDelta = pos.delta + sr.delta;

        PricePair memory newSpots = applyTakerSwapState(s, env, snap, oldPerpDelta, netDelta.amount0(), sr);

        uint256 mark = markPrice(env.modules.pricing, newSpots, s.emas);
        uint256 closedVal = uint256(perpAmount).fullMulDiv(mark, Q96);
        int256 liqFeeAmt = closedVal.fullMulDiv(env.modules.fees.liqFee(), E6).toInt256();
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
            s.positions[posId] = pos;
            s.takers[posId] = currentTaker(s);
            emit TakerAdjusted(posId, sr, funding, util);
            emitTakerLiquidated(posId, perpAmount, liqFeeAmt);
        } else {
            int256 equity;
            unchecked {
                equity = netMargin + netDelta.amount1();
            }
            uint256 remainingEquity = accountBadDebt(s, equity);
            closeTaker(s, owner, posId, remainingEquity);
            burn = true;
            emit TakerClosed(posId, sr, funding, util);
            emitTakerLiquidated(posId, perpAmount, liqFeeAmt);
        }

        transferMargin(s, -liqFeeAmt.toInt128(), liquidationFeeRecipient);
    }

    function backstopTaker(PerpStorage storage s, Env memory env, uint256 posId, uint128 marginIn, address posRecipient)
        external
    {
        Position memory pos = s.positions[posId];
        Taker memory taker = s.takers[posId];

        Snapshot memory snap = accrue(s, env);

        (int256 accruedFees, int256 funding, uint256 util) = takerFeesAccrued(s.cumls, taker, pos);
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

        refreshRatesAndEmas(s, env, snap.spots);
        transferMargin(s, marginIn.toInt128(), address(this));
        emit TakerBackstopped(posId, marginIn, posRecipient, funding, util);
    }

    function touch(PerpStorage storage s, Env memory env) external {
        Snapshot memory snap = accrue(s, env);
        refreshRatesAndEmas(s, env, snap.spots);
    }

    function donate(PerpStorage storage s, uint128 amount) external {
        unchecked {
            s.feeFund.insurance += creditInsurance(s.solvencyState, amount).toUint80();
        }
        SafeTransferLib.safeTransferFrom(USDC, msg.sender, address(this), amount);
        emit Donated(msg.sender, amount, s.solvencyState.badDebt, s.feeFund.insurance);
    }

    function accrue(PerpStorage storage s, Env memory env) internal returns (Snapshot memory snap) {
        (snap.tick, snap.sqrtAmmPrice, snap.spots.ammPrice) = poolState(env.poolId);
        snap.spots.index = uint128(env.modules.beacon.index());

        Rates memory lastRates = s.rates;
        uint256 dt;
        unchecked {
            dt = block.timestamp - lastRates.lastTouch;
        }
        uint256 dtDays = dt.fullMulDiv(Q96, ONE_DAY);

        snap.emas = calcEmas(s.emas, snap.spots, env.emaWindow, dt);
        snap.markPrice = markPrice(env.modules.pricing, snap.spots, snap.emas);

        int256 fundingAccrued = lastRates.fundingPerDay.sFullMulDiv(dtDays.toInt256(), WAD, false);
        unchecked {
            s.cumls.fundingX96 += fundingAccrued;
            s.cumls.fundingDivSqrtPX96 += fundingAccrued.sFullMulDiv(INT_Q96, snap.sqrtAmmPrice, false);
        }

        uint256 dtDaysMultMark = dtDays.fullMulDiv(snap.markPrice, Q96);
        uint256 longUtilFeesAccrued = lastRates.longUtilFeePerDay.mulWad(dtDaysMultMark);
        uint256 shortUtilFeesAccrued = lastRates.shortUtilFeePerDay.mulWad(dtDaysMultMark);

        unchecked {
            s.cumls.longUtilPaymentsX96 += longUtilFeesAccrued;
            s.cumls.shortUtilPaymentsX96 += shortUtilFeesAccrued;
        }

        unchecked {
            if (s.cap.long != 0) s.cumls.longUtilEarningsX96 += longUtilFeesAccrued.fullMulDiv(s.oi.long, s.cap.long);
            if (s.cap.short != 0) {
                s.cumls.shortUtilEarningsX96 += shortUtilFeesAccrued.fullMulDiv(s.oi.short, s.cap.short);
            }
        }

        emit CumulativesAccrued(s.cumls);
    }

    function refreshRatesAndEmas(PerpStorage storage s, Env memory env, PricePair memory newSpots) internal {
        Rates memory newRates;

        uint256 dt;
        unchecked {
            dt = block.timestamp - s.rates.lastTouch;
        }
        newRates.lastTouch = uint40(block.timestamp);
        s.emas = calcEmas(s.emas, newSpots, env.emaWindow, dt);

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
        returns (Delta delta, uint256 lpFees)
    {
        LiqParams memory params = LiqParams(tickLower, tickUpper, liquidityDelta, bytes32(posId));
        bytes memory encodedDelta = POOL_MANAGER.unlock(abi.encode(MODIFY_LIQUIDITY, abi.encode(params)));
        (Delta totalDelta, Delta feeDelta) = abi.decode(encodedDelta, (Delta, Delta));

        delta = totalDelta - feeDelta;
        lpFees = feeDelta.amount1().toUint256();
    }

    function swap(PerpStorage storage s, Env memory env, int256 perpDelta, Snapshot memory snap)
        internal
        returns (SwapResult memory sr)
    {
        if (perpDelta == 0) return SwapResult(Delta.wrap(0), snap.spots.ammPrice, 0, 0, 0, 0, 0);

        bool zfo = perpDelta < 0;
        SwapParams memory params = SwapParams(zfo, perpDelta, zfo ? UNI_MIN_SQRT_PRICE : UNI_MAX_SQRT_PRICE);
        bytes memory encodedDelta = POOL_MANAGER.unlock(abi.encode(SWAP, abi.encode(params)));
        sr.delta = abi.decode(encodedDelta, (Delta));

        if (sr.delta.amount0() != perpDelta) revert InsufficientLiquidityToFill();

        int24 tick;
        uint160 sqrtAmmPrice;
        (tick, sqrtAmmPrice, sr.ammPrice) = poolState(env.poolId);

        crossTicks(s, env.poolId, snap.tick, tick, zfo);

        (uint256 sqrtMin, uint256 sqrtMax) = env.modules.priceImpact
            .sqrtPriceBounds(snap.spots.ammPrice, snap.spots.index, snap.emas.ammPrice, snap.emas.index);
        if (sqrtAmmPrice < sqrtMin || sqrtAmmPrice > sqrtMax) revert PriceImpactTooHigh();

        (uint24 creatorFee, uint24 insuranceFee, uint24 lpFee) = env.modules.fees.fees();
        uint256 volume = sr.delta.amount1().abs();

        sr.lpFeeAmt = volume.fullMulDivUp(lpFee, E6);
        POOL_MANAGER.unlock(abi.encode(DONATE, abi.encode(sr.lpFeeAmt)));

        sr.protocolFeeAmt = volume.fullMulDivUp(env.protocolFee, E6);
        sr.creatorFeeAmt = volume.fullMulDivUp(creatorFee, E6);
        sr.insuranceFeeAmt = volume.fullMulDivUp(insuranceFee, E6);

        FeeFund memory feeFund = s.feeFund;
        uint256 nonInsuranceFeeAmt;
        unchecked {
            nonInsuranceFeeAmt = sr.protocolFeeAmt + sr.creatorFeeAmt;
        }
        uint256 remainingNonInsuranceFees = socializeLoss(s.solvencyState, nonInsuranceFeeAmt);
        if (nonInsuranceFeeAmt != 0) {
            uint256 protocolFees = remainingNonInsuranceFees.fullMulDiv(sr.protocolFeeAmt, nonInsuranceFeeAmt);
            unchecked {
                feeFund.protocolFees += protocolFees.toUint80();
                feeFund.creatorFees += (remainingNonInsuranceFees - protocolFees).toUint80();
            }
        }
        unchecked {
            feeFund.insurance += creditInsurance(s.solvencyState, sr.insuranceFeeAmt).toUint80();
        }
        s.feeFund = feeFund;

        unchecked {
            sr.totalFeeAmt = (sr.lpFeeAmt + sr.protocolFeeAmt + sr.creatorFeeAmt + sr.insuranceFeeAmt).toInt256();
        }
    }

    function isHealthy(int256 equity, uint256 posVal, uint24 refMr) internal pure returns (bool) {
        unchecked {
            return (equity <= 0 ? 0 : equity.toUint256().fullMulDiv(E6, posVal + 1)) >= refMr;
        }
    }

    function calcCapacity(uint160 sqrtAmmPrice, uint160 sqrtPriceLower, uint160 sqrtPriceUpper, uint128 liquidity)
        internal
        pure
        returns (Capacity memory cap)
    {
        if (sqrtAmmPrice <= sqrtPriceLower) {
            cap.long = uint128(LiqAmts.getAmount0ForLiquidity(sqrtPriceLower, sqrtPriceUpper, liquidity));
        } else if (sqrtAmmPrice < sqrtPriceUpper) {
            cap.long = uint128(LiqAmts.getAmount0ForLiquidity(sqrtAmmPrice, sqrtPriceUpper, liquidity));
            cap.short = uint128(LiqAmts.getAmount0ForLiquidity(sqrtPriceLower, sqrtAmmPrice, liquidity));
        } else {
            cap.short = uint128(LiqAmts.getAmount0ForLiquidity(sqrtPriceLower, sqrtPriceUpper, liquidity));
        }
    }

    function checkUtilization(OpenInterest memory oi, Capacity memory cap) internal pure {
        if (oi.long > cap.long) revert LongUtilizationExceeded();
        if (oi.short > cap.short) revert ShortUtilizationExceeded();
    }

    /// @dev Early utilization guard for a new taker open: adds the requested perp delta to current open interest and
    /// checks it against capacity before any swap work. Cheaper failure for capacity-exceeding opens; the post-swap
    /// updateOpenInterest remains the authoritative check.
    function checkOpenTakerUtilization(PerpStorage storage s, int256 perpDelta) internal view {
        OpenInterest memory prospectiveOi = s.oi;
        uint128 amount = perpDelta.abs().toUint128();
        unchecked {
            if (perpDelta > 0) prospectiveOi.long += amount;
            else prospectiveOi.short += amount;
        }
        checkUtilization(prospectiveOi, s.cap);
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
        refreshRatesAndEmas(s, env, newSpots);
    }

    function removeSwapFeesFromMargin(PerpStorage storage s, SwapResult memory sr) internal {
        unchecked {
            s.solvencyState.totalMargin -= (sr.protocolFeeAmt + sr.creatorFeeAmt + sr.insuranceFeeAmt).toUint128();
        }
    }

    function updateOpenInterest(PerpStorage storage s, int128 oldPerpDelta, int128 newPerpDelta) internal {
        OpenInterest memory openInterest = s.oi;

        unchecked {
            if (oldPerpDelta > 0) openInterest.long -= oldPerpDelta.abs().toUint128();
            else if (oldPerpDelta < 0) openInterest.short -= oldPerpDelta.abs().toUint128();

            if (newPerpDelta > 0) openInterest.long += newPerpDelta.abs().toUint128();
            else if (newPerpDelta < 0) openInterest.short += newPerpDelta.abs().toUint128();
        }

        checkUtilization(openInterest, s.cap);
        s.oi = openInterest;
        emit OpenInterestUpdated(openInterest);
    }

    function proratedCapacity(Capacity memory oldCapacity, uint128 amount, uint128 total)
        internal
        pure
        returns (Capacity memory cap)
    {
        if (amount == total) return oldCapacity;
        cap.long = oldCapacity.long.fullMulDivUp(amount, total).toUint128();
        cap.short = oldCapacity.short.fullMulDivUp(amount, total).toUint128();
    }

    function creditInsurance(SolvencyState storage solvency, uint256 originalAmt)
        internal
        returns (uint256 remainingAmt)
    {
        if (originalAmt == 0) return 0;

        uint256 debt = solvency.badDebt;
        if (debt == 0) return originalAmt;

        uint256 debtPayment = originalAmt > debt ? debt : originalAmt;
        unchecked {
            solvency.badDebt = (debt - debtPayment).toUint128();

            remainingAmt = originalAmt - debtPayment;
        }
    }

    function accountBadDebt(PerpStorage storage s, int256 equity) internal returns (uint256 remainingEquity) {
        if (equity >= 0) return equity.toUint256();
        remainingEquity = 0;

        uint256 badDebt = equity.abs();
        uint256 insurance = s.feeFund.insurance;
        if (badDebt <= insurance) {
            unchecked {
                s.feeFund.insurance -= badDebt.toUint80();
            }
            return 0;
        }

        s.feeFund.insurance = 0;
        unchecked {
            s.solvencyState.badDebt += (badDebt - insurance).toUint128();
        }
        emit BadDebtAccounted(badDebt, s.feeFund.insurance, s.solvencyState.badDebt);
    }

    function socializeLoss(SolvencyState storage solvency, uint256 originalAmt)
        internal
        returns (uint256 remainingAmt)
    {
        if (originalAmt == 0) return 0;

        uint256 debt = solvency.badDebt;
        uint256 margin = solvency.totalMargin;

        if (debt == 0) return originalAmt;
        if (margin == 0) revert NoSystemFunds();

        uint256 fee = debt >= margin ? originalAmt : originalAmt.fullMulDivUp(debt, margin);
        if (fee > debt) fee = debt;

        unchecked {
            solvency.badDebt -= fee.toUint128();
        }

        emit LossSocialized(originalAmt, fee, solvency.badDebt);
        unchecked {
            return originalAmt - fee;
        }
    }

    function emitMakerLiquidated(uint256 posId, uint128 liquidityAmount, int256 liqFeeAmt) internal {
        emit MakerLiquidated(posId, liquidityAmount, liqFeeAmt.toUint256());
    }

    function emitTakerLiquidated(uint256 posId, uint128 perpAmount, int256 liqFeeAmt) internal {
        emit TakerLiquidated(posId, perpAmount, liqFeeAmt.toUint256());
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
        int256 residualVal;
        unchecked {
            liquidityVal = perps.fullMulDivN(markP, Q96_RES) + usd;
            residualVal = delta.amount0().sFullMulDiv(markP.toInt256(), Q96, false) + delta.amount1();
        }
        posVal = liquidityVal;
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

    /// @dev `cumls` is the accrued global cumulatives at settlement time. Write paths pass `s.cumls` (bumped by
    /// `accrue`); the settled-preview views pass an in-memory accrual so the same math serves both.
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

    /// @dev `cumls` is the accrued global cumulatives at settlement time. Write paths pass `s.cumls` (bumped by
    /// `accrue`); the settled-preview views pass an in-memory accrual so the same math serves both.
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

    /* SETTLED PREVIEW VIEWS */

    /// @dev View-only mirror of `accrue`: advances the global cumulatives, mark price, and pool snapshot to the current
    /// block in memory without mutating storage. The settled-preview views feed the returned `cumls` into the same fee
    /// math the write paths use, so a preview matches what the next state-changing call would settle.
    function previewAccrue(PerpStorage storage s, Env memory env)
        internal
        view
        returns (Cumulatives memory cumls, uint256 markP, uint160 sqrtAmmPrice, int24 tick)
    {
        PricePair memory spots;
        (tick, sqrtAmmPrice, spots.ammPrice) = poolState(env.poolId);
        spots.index = uint128(env.modules.beacon.index());

        Rates memory lastRates = s.rates;
        uint256 dt;
        unchecked {
            dt = block.timestamp - lastRates.lastTouch;
        }
        uint256 dtDays = dt.fullMulDiv(Q96, ONE_DAY);

        PricePair memory emas = calcEmas(s.emas, spots, env.emaWindow, dt);
        markP = markPrice(env.modules.pricing, spots, emas);

        cumls = s.cumls;

        int256 fundingAccrued = lastRates.fundingPerDay.sFullMulDiv(dtDays.toInt256(), WAD, false);
        unchecked {
            cumls.fundingX96 += fundingAccrued;
            cumls.fundingDivSqrtPX96 += fundingAccrued.sFullMulDiv(INT_Q96, sqrtAmmPrice, false);
        }

        uint256 dtDaysMultMark = dtDays.fullMulDiv(markP, Q96);
        uint256 longUtilFeesAccrued = lastRates.longUtilFeePerDay.mulWad(dtDaysMultMark);
        uint256 shortUtilFeesAccrued = lastRates.shortUtilFeePerDay.mulWad(dtDaysMultMark);

        unchecked {
            cumls.longUtilPaymentsX96 += longUtilFeesAccrued;
            cumls.shortUtilPaymentsX96 += shortUtilFeesAccrued;
            if (s.cap.long != 0) cumls.longUtilEarningsX96 += longUtilFeesAccrued.fullMulDiv(s.oi.long, s.cap.long);
            if (s.cap.short != 0) cumls.shortUtilEarningsX96 += shortUtilFeesAccrued.fullMulDiv(s.oi.short, s.cap.short);
        }
    }

    /// @dev Uncollected token1 (USD) LP fees owed to a maker position, read from the pool the same way a zero-delta
    /// `modifyLiq` poke would settle them. Returns 0 for a position with no live liquidity.
    function pendingLpFees(PoolId poolId, uint256 posId, int24 tickLower, int24 tickUpper)
        internal
        view
        returns (uint256 lpFees)
    {
        (uint128 liquidity,, uint256 feeGrowthInside1LastX128) =
            StateLibrary.getPositionInfo(POOL_MANAGER, poolId, address(this), tickLower, tickUpper, bytes32(posId));
        if (liquidity == 0) return 0;
        (, uint256 feeGrowthInside1X128) = StateLibrary.getFeeGrowthInside(POOL_MANAGER, poolId, tickLower, tickUpper);
        unchecked {
            lpFees = (feeGrowthInside1X128 - feeGrowthInside1LastX128).fullMulDiv(liquidity, 1 << 128);
        }
    }

    /// @dev Settled preview of a maker position at the current block. Mirrors the settlement in `adjustMaker` /
    /// `liquidateMaker`: margin settles pending LP fees in and net time fees out, and health is evaluated against the
    /// liquidation threshold using signed settled margin plus mark-priced PnL. `p.healthy == false` means the position
    /// is currently liquidatable.
    function previewMaker(PerpStorage storage s, Env memory env, uint256 posId)
        internal
        view
        returns (MakerPreview memory p)
    {
        Position memory pos = s.positions[posId];
        Maker memory maker = s.makers[posId];

        (Cumulatives memory cumls, uint256 markP, uint160 sqrtAmmPrice, int24 tick) = previewAccrue(s, env);

        uint160 sqrtPl = TickMath.getSqrtPriceAtTick(maker.tickLower);
        uint160 sqrtPu = TickMath.getSqrtPriceAtTick(maker.tickUpper);

        MakerFunding memory makerFunding = makerCumlFunding(s, cumls, maker.tickLower, maker.tickUpper, tick);
        MakerTimeFees memory timeFees = makerFeesAccrued(cumls, pos, maker, makerFunding, sqrtPl, sqrtPu);

        p.pendingFunding = timeFees.funding;
        p.pendingLongUtil = timeFees.longUtil;
        p.pendingShortUtil = timeFees.shortUtil;
        p.pendingLpFees = pendingLpFees(env.poolId, posId, maker.tickLower, maker.tickUpper);

        int256 settledMargin;
        unchecked {
            settledMargin = pos.margin.toInt256() + p.pendingLpFees.toInt256() - timeFees.total;
        }
        p.margin = settledMargin < 0 ? 0 : settledMargin.toUint256();

        (p.value, p.pnl) = valPnl(pos.delta, sqrtAmmPrice, sqrtPl, sqrtPu, maker.liquidity, markP);
        unchecked {
            p.equity = settledMargin + p.pnl;
        }
        p.healthy = isHealthy(p.equity, p.value, pos.liqMarginRatio);
    }

    /// @dev Settled preview of a taker position at the current block. Mirrors the settlement in `adjustTaker` /
    /// `liquidateTaker`: margin settles net time fees out, and health is evaluated against the liquidation threshold
    /// using signed settled margin plus mark-priced PnL. `p.healthy == false` means the position is currently
    /// liquidatable.
    function previewTaker(PerpStorage storage s, Env memory env, uint256 posId)
        internal
        view
        returns (TakerPreview memory p)
    {
        Position memory pos = s.positions[posId];
        Taker memory taker = s.takers[posId];

        (Cumulatives memory cumls, uint256 markP,,) = previewAccrue(s, env);

        (int256 accruedFees, int256 funding, uint256 util) = takerFeesAccrued(cumls, taker, pos);
        p.pendingFunding = funding;
        p.pendingUtil = util;

        int256 settledMargin;
        unchecked {
            settledMargin = pos.margin.toInt256() - accruedFees;
        }
        p.margin = settledMargin < 0 ? 0 : settledMargin.toUint256();

        (p.value, p.pnl) = valPnl(pos.delta, markP);
        unchecked {
            p.equity = settledMargin + p.pnl;
        }
        p.healthy = isHealthy(p.equity, p.value, pos.liqMarginRatio);
    }

    function isTickInitialized(PoolId poolId, int24 tick) internal view returns (bool) {
        (uint128 tickLowerLiquidityGrossBefore,,,) = StateLibrary.getTickInfo(POOL_MANAGER, poolId, tick);
        return tickLowerLiquidityGrossBefore > 0;
    }

    function initTick(PerpStorage storage s, int24 tick, int24 currentTick) internal {
        if (tick <= currentTick) {
            s.ticks[tick].cumlFundingOppX96 = s.cumls.fundingX96;
            s.ticks[tick].cumlFundingDivSqrtPOppX96 = s.cumls.fundingDivSqrtPX96;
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

    function crossTicks(PerpStorage storage s, PoolId poolId, int24 startingTick, int24 endingTick, bool zeroForOne)
        internal
    {
        int24 tick = zeroForOne ? startingTick - 1 : startingTick;
        bool isInitialized;

        while (true) {
            (tick, isInitialized) = nextInitializedTickWithinOneWord(poolId, tick, zeroForOne);

            if (zeroForOne ? tick < endingTick : tick > endingTick) break;

            if (isInitialized) {
                TickInfo storage tickInfo = s.ticks[tick];
                unchecked {
                    tickInfo.cumlFundingOppX96 = s.cumls.fundingX96 - tickInfo.cumlFundingOppX96;
                    tickInfo.cumlFundingDivSqrtPOppX96 = s.cumls.fundingDivSqrtPX96 - tickInfo.cumlFundingDivSqrtPOppX96;
                }
            }
            if (zeroForOne) tick--;
        }

        if (startingTick != endingTick) emit TicksCrossed(startingTick, endingTick, zeroForOne);
    }

    /// @dev `cumls` is the accrued global cumulatives at settlement time. Write paths pass `s.cumls` (bumped by
    /// `accrue`); the settled-preview views pass an in-memory accrual so the same math serves both. The per-tick
    /// funding snapshots are read from storage and are unaffected by accrual.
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

    function nextInitializedTickWithinOneWord(PoolId poolId, int24 tick, bool lte)
        internal
        view
        returns (int24 next, bool initialized)
    {
        unchecked {
            int24 compressed = TickBitmap.compress(tick, TICK_SPACING);

            if (lte) {
                (int16 wordPos, uint8 bitPos) = TickBitmap.position(compressed);
                uint256 mask = type(uint256).max >> (uint256(type(uint8).max) - bitPos);
                uint256 masked = StateLibrary.getTickBitmap(POOL_MANAGER, poolId, wordPos) & mask;

                initialized = masked != 0;
                next = initialized
                    ? (compressed - int24(uint24(bitPos - BitMath.mostSignificantBit(masked)))) * TICK_SPACING
                    : (compressed - int24(uint24(bitPos))) * TICK_SPACING;
            } else {
                (int16 wordPos, uint8 bitPos) = TickBitmap.position(++compressed);
                uint256 mask = ~((1 << bitPos) - 1);
                uint256 masked = StateLibrary.getTickBitmap(POOL_MANAGER, poolId, wordPos) & mask;

                initialized = masked != 0;
                next = initialized
                    ? (compressed + int24(uint24(BitMath.leastSignificantBit(masked) - bitPos))) * TICK_SPACING
                    : (compressed + int24(uint24(type(uint8).max - bitPos))) * TICK_SPACING;
            }
        }
    }

    function currentTaker(PerpStorage storage s) internal view returns (Taker memory) {
        return Taker(s.cumls.longUtilPaymentsX96, s.cumls.shortUtilPaymentsX96);
    }

    function poolState(PoolId poolId) internal view returns (int24 tick, uint160 sqrtAmmPriceX96, uint128 ammPriceX96) {
        (sqrtAmmPriceX96, tick,,) = StateLibrary.getSlot0(POOL_MANAGER, poolId);
        ammPriceX96 = uint128(sqrtAmmPriceX96.fullMulDivN(sqrtAmmPriceX96, Q96_RES));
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
        } else if (marginDelta < 0) {
            SafeTransferLib.safeTransfer(USDC, to, socializeLoss(s.solvencyState, marginDelta.abs()));
        }

        unchecked {
            s.solvencyState.totalMargin = (s.solvencyState.totalMargin.toInt256() + marginDelta).toUint256().toUint128();
        }
        emit MarginTransferred(marginDelta, s.solvencyState.totalMargin);
    }
}
