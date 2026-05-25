// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import "./Errors.sol";
import "./Events.sol";
import "./Constants.sol";
import "./SharedStructs.sol";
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
/// This contract manages a single perp market. It stores all state and delegates market logic to PerpLogic. It exposes

/// @dev GENERAL DEFINITIONS
/// * ammPrice: Price implied by this market's Uniswap V4 pool.
/// * index: External reference price provided by this market's beacon.
/// * markPrice: Estimated fair perp price produced by this market's Pricing module.
/// * margin: Settled USD collateral backing a position. PnL, funding, fees, and other cash flows are paid from and
///   credited to this balance.
///
/// * perpDelta: Net perp balance of a position. If negative, the position owes this amount of perps to the market.
/// * usdDelta: Net USD balance of a position. If negative, the position owes this amount of USD to the market.
///
/// * positionValue: Estimated fair value of a position's signed balances.
///   - Takers: |perpDelta| * markPrice
///   - Makers: |perpDelta| * markPrice + |usdDelta|
///
/// * liquidityValue: Estimated fair value of a maker liquidity position's AMM inventory.
///   - Makers: positionValue(getAmountsForLiquidity())
///
/// * unrealizedPnl:
///   - Takers: perpDelta * markPrice + usdDelta
///   - Makers: liquidityValue - positionValue
///
/// * equity: margin + unrealizedPnl - funding - fees
/// * marginRatio: equity / positionValue
///
/// @dev UNISWAP & AMM MECHANICS
/// This perp references a dedicated Uniswap V4 pool for pricing and liquidity mechanics.
///
/// When a market is created, two ERC20 accounting tokens are deployed and used to initialize the pool:
///   - currency0: represents perp contracts.
///   - currency1: represents USD.
///
/// These tokens are internal accounting units with no intended external value. They exist to represent balances used
/// for AMM pricing calculations. Users never receive or interact with accounting tokens directly.
///
/// All accounting-token inventory is held by the Uniswap V4 PoolManager. This contract receives and burns ERC6909
/// claim tokens from the PoolManager to track internal AMM balances as liquidity is modified, swaps execute, and
/// positions are settled.
///
/// User actions are routed through this contract:
///   1. PerpLogic computes the required liquidity, swap, or settlement deltas.
///   2. This contract enters the PoolManager unlock callback and applies the AMM operation.
///   3. Claim-token balances and position credits/debts are updated to reflect the resulting deltas.
///
/// @dev MAKER POSITIONS
/// Makers borrow assets from the market and supply them as passive Uniswap V4 liquidity within a specified price range.
/// In exchange, they earn LP fees from in-range taker volume and utilization-fee rewards from taker open interest that
/// consumes their provided capacity.
///
/// When opening a maker position, the maker borrows some combination of perps and USD from the market depending on the
/// chosen range and current AMM price:
///   - If the range is entirely above the price, the position consists only of perps. These perps act as inventory for
///     takers buying perps and paying USD as price moves upward through the range.
///   - If the range is entirely below the price, the position consists only of USD. This USD acts as inventory for
///     takers selling perps and receiving USD as price moves downward through the range.
///   - If the price lies inside the range, the position holds both perps and USD and provides inventory for both trade
///     directions.
///
/// The borrowed assets are recorded as position debt. The maker also receives a liquidity amount, L, representing the
/// AMM inventory claim for that range. As takers trade, this inventory changes continuously. The maker is effectively
/// the counterparty to taker flow and temporarily holds exposure equivalent to an opposite-side taker position.
///
/// To close a maker position, its liquidity must be reduced to zero. If AMM price movement leaves residual perp
/// exposure after liquidity removal, the maker is converted into a taker position that must be managed or closed
/// separately.
///
/// @dev TAKER POSITIONS
/// Takers buy or sell perps with leverage to take directional exposure.
///
/// Long positions have positive perpDelta: the taker buys perps for USD and later sells them to close. If price rises,
/// the taker sells for more USD and profits. If price falls, the taker receives less USD and loses.
///
/// Short positions have negative perpDelta: the taker borrows perps and sells them for USD. Later, they buy back perps
/// to repay the debt. If price falls, the repurchase is cheaper and the taker profits. If price rises, closing costs
/// more USD and the taker loses.
///
/// Trades execute through the AMM. The taker specifies a perp amount and an amount limit. After the swap, the position
/// records:
///   - perpDelta: net perps held or owed by the position.
///   - usdDelta: net USD held or owed by the position.
///
/// One balance is inventory held by the position and the other is debt owed to the market.
///
/// @dev FUNDING
/// Funding is a time-based payment between long and short perp exposure. The funding rate is returned by the market's
/// Funding module and is expressed per day per unit of perp notional. If the rate is positive, long exposure pays short
/// exposure. If the rate is negative, short exposure pays long exposure.
///
/// Funding incentivizes AMM price convergence toward the index. The exact calculation is module-defined, but generally
/// the rate should increase as AMM price moves above the index and decrease as AMM price moves below it.
///
/// Makers also pay or receive funding when their liquidity inventory creates impermanent perp exposure. That exposure
/// is accounted for using the same cumulative funding system as taker exposure.
///
/// Funding accrues continuously and is realized when a position is adjusted, closed, liquidated, or backstopped.
/// Unrealized funding still affects equity and can make a position liquidatable.
///
/// @dev FEES
/// Takers pay volume-based fees on swaps. Volume is the resulting absolute USD delta from the swap.
///
/// The following fees apply:
///   - Creator fee: reserved for the market owner.
///   - Insurance fee: credited to the insurance fund for bad debt coverage.
///   - LP fee: distributed through the AMM to in-range maker liquidity.
///   - Protocol fee: reserved for the protocol according to the ProtocolFeeManager.
///
/// Creator, insurance, and LP fees are returned by the market's Fees module. The protocol fee is read from the
/// ProtocolFeeManager and can be synced by this contract.
///
/// Opening fees are deducted from the taker's initial margin. Subsequent adjust and close operations settle additional
/// fees against the position's margin.
///
/// @dev UTILIZATION
/// Maker liquidity creates long and short capacity. Taker open interest consumes that capacity depending on direction.
/// Long taker exposure consumes long capacity; short taker exposure consumes short capacity.
///
/// Utilization is measured as openInterest / capacity for each side and is passed to the Fees module. The returned
/// utilization fee rates are charged to takers over time and credited to makers that supplied the consumed capacity.
///
/// A trade or liquidity removal reverts if it would leave long or short open interest above available capacity.
///
/// @dev MARGIN RATIOS, LIQUIDATIONS & BACKSTOPS
/// When a maker or taker opens a position, its margin ratio must exceed the initial margin ratio returned by the
/// MarginRatios module. Each position stores liquidation and backstop margin ratios at creation or conversion time.
///
/// If a position's margin ratio falls below its liquidation margin ratio, it can be liquidated. Liquidation closes or
/// converts the unsafe position and pays a liquidation fee, returned by the Fees module, to the liquidator.
///
/// If a position's margin ratio falls below its backstop margin ratio, another account can add margin through the
/// backstop path and receive the NFT representing that position. The added margin must restore the position above its
/// liquidation margin ratio.
///
/// Maker liquidations first remove liquidity. If residual perp exposure remains, the maker converts into a taker
/// position with taker margin ratios. That resulting taker position may be liquidatable immediately.
///
/// @dev BAD DEBT
/// Bad debt occurs when a position is closed with negative equity. The insurance fund is used first. If insurance is
/// insufficient, the remainder is recorded as outstanding bad debt.
///
/// While outstanding bad debt exists, outgoing margin payouts and fee withdrawals are socialized by charging a
/// recapitalization amount against payouts. Insurance inflows are routed to repay outstanding bad debt before rebuilding
/// the insurance fund.
///
/// @dev PRICE IMPACT
/// Because pricing relies on an AMM, large swaps can manipulate prices, especially in low-liquidity markets. The
/// PriceImpact module returns dynamic sqrt-price bounds for a proposed swap. Trades that would move the AMM outside
/// those bounds revert.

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
            lastCumlFunding: makerCumlFunding(s, p.tickLower, p.tickUpper, snap.tick)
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

        MakerFunding memory makerFunding = makerCumlFunding(s, maker.tickLower, maker.tickUpper, snap.tick);
        MakerTimeFees memory timeFees = makerFeesAccrued(s, pos, maker, makerFunding, sqrtPl, sqrtPu);

        pos.margin =
            (pos.margin.toInt256() + p.marginDelta + lpFees.toInt256() - timeFees.total).toUint256().toUint128();
        pos.delta = pos.delta + delta;
        pos.lastCumlFundingX96 = s.cumls.fundingX96;

        maker.liquidity = (oldLiquidity.toInt128() + p.liquidityDelta).toUint256().toUint128();
        maker.lastLongUtilEarningsX96 = s.cumls.longUtilEarningsX96;
        maker.lastShortUtilEarningsX96 = s.cumls.shortUtilEarningsX96;
        maker.lastCumlFunding = makerFunding;

        Capacity memory cap;
        if (p.liquidityDelta > 0) {
            cap = calcCapacity(snap.sqrtAmmPrice, sqrtPl, sqrtPu, p.liquidityDelta.abs().toUint128());
            updateCapacity(s, cap, true);
        } else if (p.liquidityDelta < 0) {
            uint128 removedLiquidity = p.liquidityDelta.abs().toUint128();
            if (removedLiquidity == oldLiquidity) {
                cap = oldCapacity;
            } else {
                cap.long = oldCapacity.long.fullMulDivUp(removedLiquidity, oldLiquidity).toUint128();
                cap.short = oldCapacity.short.fullMulDivUp(removedLiquidity, oldLiquidity).toUint128();
            }
            updateCapacity(s, cap, false);
        }

        if (p.marginDelta < 0 && pos.margin.toInt256() < INT_MIN_OPENING_MARGIN) revert MarginTooLow();
        transferMargin(s, p.marginDelta, msg.sender);

        if (maker.liquidity != 0) {
            (uint256 val, int256 pnl) =
                valPnl(pos.delta, snap.sqrtAmmPrice, sqrtPl, sqrtPu, maker.liquidity, snap.markPrice);
            if (!isHealthy(pos.margin.toInt256() + pnl, val, pos.liqMarginRatio)) revert MarginRatioTooLow();

            if (p.liquidityDelta > 0) {
                maker.capacity.long = oldCapacity.long + cap.long;
                maker.capacity.short = oldCapacity.short + cap.short;
            } else {
                maker.capacity.long = oldCapacity.long - cap.long;
                maker.capacity.short = oldCapacity.short - cap.short;
            }

            s.positions[p.posId] = pos;
            s.makers[p.posId] = maker;
            emit MakerAdjusted(p.posId, timeFees.funding, timeFees.longUtil, timeFees.shortUtil, lpFees);
        } else {
            int256 equity = pos.margin.toInt256() + pos.delta.amount1();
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
                emit MakerConverted(p.posId, timeFees.funding, timeFees.longUtil, timeFees.shortUtil, lpFees, 0, false);
            } else {
                transferMargin(s, -(pos.margin.toInt128() + pos.delta.amount1()), msg.sender);
                burn = true;
                emit MakerClosed(p.posId, timeFees.funding, timeFees.longUtil, timeFees.shortUtil, lpFees, 0, false);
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
        MakerFunding memory makerFunding = makerCumlFunding(s, maker.tickLower, maker.tickUpper, snap.tick);
        MakerTimeFees memory timeFees = makerFeesAccrued(s, pos, maker, makerFunding, sqrtPl, sqrtPu);
        uint256 liqFeeBase = val.fullMulDiv(liquidityAmount, oldLiquidity);
        int256 liqFeeAmt = liqFeeBase.fullMulDiv(env.modules.fees.liqFee(), E6).toInt256();

        (Delta delta, uint256 lpFees) = modifyLiq(posId, maker.tickLower, maker.tickUpper, -liquidityAmount.toInt128());

        int256 marginBeforeLiqFee = pos.margin.toInt256() + lpFees.toInt256() - timeFees.total;
        int256 netMargin = marginBeforeLiqFee - liqFeeAmt;
        pos.delta = pos.delta + delta;
        pos.lastCumlFundingX96 = s.cumls.fundingX96;

        Capacity memory cap;
        if (liquidityAmount == oldLiquidity) {
            cap = maker.capacity;
        } else {
            cap.long = maker.capacity.long.fullMulDivUp(liquidityAmount, oldLiquidity).toUint128();
            cap.short = maker.capacity.short.fullMulDivUp(liquidityAmount, oldLiquidity).toUint128();
        }
        updateCapacity(s, cap, false);

        if (isHealthy(marginBeforeLiqFee + pnl, val, pos.liqMarginRatio)) revert NotLiquidatable();

        maker.liquidity = oldLiquidity - liquidityAmount;
        maker.lastCumlFunding = makerFunding;
        maker.lastLongUtilEarningsX96 = s.cumls.longUtilEarningsX96;
        maker.lastShortUtilEarningsX96 = s.cumls.shortUtilEarningsX96;

        if (maker.liquidity != 0) {
            if (netMargin < 0) revert NegativeMargin();
            pos.margin = netMargin.toUint256().toUint128();
            maker.capacity.long -= cap.long;
            maker.capacity.short -= cap.short;
            s.positions[posId] = pos;
            s.makers[posId] = maker;
            emit MakerAdjusted(posId, timeFees.funding, timeFees.longUtil, timeFees.shortUtil, lpFees);
        } else {
            uint256 remainingEquity = accountBadDebt(s, netMargin + pos.delta.amount1());
            pos.margin = remainingEquity.toUint128();
            pos.delta = toBalanceDelta(pos.delta.amount0(), 0);

            deleteTicks(s, env.poolId, maker.tickLower, maker.tickUpper);

            if (pos.delta.amount0() != 0) {
                (, pos.liqMarginRatio, pos.backstopMarginRatio) = env.modules.marginRatios.takerMarginRatios();
                s.positions[posId] = pos;
                Taker memory taker = currentTaker(s);
                s.takers[posId] = taker;
                updateOpenInterest(s, 0, pos.delta.amount0());
                emit MakerConverted(
                    posId, timeFees.funding, timeFees.longUtil, timeFees.shortUtil, lpFees, liqFeeAmt.toUint256(), true
                );
            } else {
                transferMargin(s, -(pos.margin.toInt128() + pos.delta.amount1()), owner);
                burn = true;
                emit MakerClosed(
                    posId, timeFees.funding, timeFees.longUtil, timeFees.shortUtil, lpFees, liqFeeAmt.toUint256(), true
                );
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

        MakerFunding memory makerFunding = makerCumlFunding(s, maker.tickLower, maker.tickUpper, snap.tick);
        MakerTimeFees memory timeFees = makerFeesAccrued(s, pos, maker, makerFunding, sqrtPl, sqrtPu);
        (, uint256 lpFees) = modifyLiq(posId, maker.tickLower, maker.tickUpper, 0);

        int256 marginBefore = pos.margin.toInt256() + lpFees.toInt256() - timeFees.total;
        pos.margin = (marginBefore + marginIn.toInt256()).toUint256().toUint128();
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

        Snapshot memory snap = accrue(s, env);

        SwapResult memory sr = swap(s, env, p.perpDelta, snap);
        checkTakerAmountLimits(sr.delta, p.amt1Limit);

        updateOpenInterest(s, 0, sr.delta.amount0());
        PricePair memory newSpots = PricePair(sr.ammPrice.toUint128(), snap.spots.index);
        refreshRatesAndEmas(s, env, newSpots);

        int256 netMargin = p.margin.toInt256() - sr.totalFeeAmt;
        if (netMargin < INT_MIN_OPENING_MARGIN) revert MarginTooLow();
        (uint24 initMr, uint24 liquidationMr, uint24 backstopMr) = env.modules.marginRatios.takerMarginRatios();

        s.positions[posId] =
            Position(sr.delta, netMargin.toUint256().toUint128(), liquidationMr, backstopMr, s.cumls.fundingX96);
        s.takers[posId] = currentTaker(s);

        (uint256 val, int256 pnl) = valPnl(sr.delta, markPrice(env.modules.pricing, newSpots, s.emas));
        if (!isHealthy(netMargin + pnl, val, initMr)) revert MarginRatioTooLow();

        transferMargin(s, p.margin.toInt128(), address(this));
        s.solvencyState.totalMargin -= (sr.protocolFeeAmt + sr.creatorFeeAmt + sr.insuranceFeeAmt).toUint128();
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
        updateOpenInterest(s, pos.delta.amount0(), netDelta.amount0());
        PricePair memory newSpots = PricePair(sr.ammPrice.toUint128(), snap.spots.index);
        refreshRatesAndEmas(s, env, newSpots);

        (int256 accruedFees, int256 funding, uint256 util) = takerFeesAccrued(s, taker, pos);
        int256 netMargin = pos.margin.toInt128() + p.marginDelta - accruedFees - sr.totalFeeAmt;
        s.solvencyState.totalMargin -= (sr.protocolFeeAmt + sr.creatorFeeAmt + sr.insuranceFeeAmt).toUint128();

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
            int256 equity = netMargin + netDelta.amount1();
            if (equity < 0) revert NegativeEquity();
            closeTaker(s, msg.sender, p.posId, equity.toUint256());
            burn = true;
            emit TakerClosed(p.posId, sr, funding, util, 0, false);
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
        (int256 accruedFees, int256 funding, uint256 util) = takerFeesAccrued(s, taker, pos);
        int256 settledMargin = pos.margin.toInt256() - accruedFees;
        if (isHealthy(settledMargin + pnl, val, pos.liqMarginRatio)) revert NotLiquidatable();

        int256 perpDelta = oldPerpDelta > 0 ? -perpAmount.toInt256() : perpAmount.toInt256();
        SwapResult memory sr = swap(s, env, perpDelta, snap);

        Delta netDelta = pos.delta + sr.delta;

        updateOpenInterest(s, oldPerpDelta, netDelta.amount0());
        PricePair memory newSpots = PricePair(sr.ammPrice.toUint128(), snap.spots.index);
        refreshRatesAndEmas(s, env, newSpots);

        uint256 mark = markPrice(env.modules.pricing, newSpots, s.emas);
        uint256 closedVal = uint256(perpAmount).fullMulDiv(mark, Q96);
        int256 liqFeeAmt = closedVal.fullMulDiv(env.modules.fees.liqFee(), E6).toInt256();
        int256 netMargin = settledMargin - sr.totalFeeAmt - liqFeeAmt;
        s.solvencyState.totalMargin -= (sr.protocolFeeAmt + sr.creatorFeeAmt + sr.insuranceFeeAmt).toUint128();

        if (netDelta.amount0() != 0) {
            if (netMargin < 0) revert NegativeMargin();
            pos.delta = netDelta;
            pos.margin = netMargin.toUint256().toUint128();
            pos.lastCumlFundingX96 = s.cumls.fundingX96;
            s.positions[posId] = pos;
            s.takers[posId] = currentTaker(s);
            emit TakerAdjusted(posId, sr, funding, util);
        } else {
            int256 equity = netMargin + netDelta.amount1();
            uint256 remainingEquity = accountBadDebt(s, equity);
            closeTaker(s, owner, posId, remainingEquity);
            burn = true;
            emit TakerClosed(posId, sr, funding, util, liqFeeAmt.toUint256(), true);
        }

        transferMargin(s, -liqFeeAmt.toInt128(), liquidationFeeRecipient);
    }

    function backstopTaker(PerpStorage storage s, Env memory env, uint256 posId, uint128 marginIn, address posRecipient)
        external
    {
        Position memory pos = s.positions[posId];
        Taker memory taker = s.takers[posId];

        Snapshot memory snap = accrue(s, env);

        (int256 accruedFees, int256 funding, uint256 util) = takerFeesAccrued(s, taker, pos);
        int256 netMargin = pos.margin.toInt256() - accruedFees;
        pos.lastCumlFundingX96 = s.cumls.fundingX96;
        taker = currentTaker(s);

        (uint256 val, int256 pnl) = valPnl(pos.delta, markPrice(env.modules.pricing, snap.spots, snap.emas));

        if (isHealthy(netMargin + pnl, val, pos.backstopMarginRatio)) revert NotLiquidatable();
        pos.margin = (netMargin + marginIn.toInt256()).toUint256().toUint128();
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
        s.feeFund.insurance += creditInsurance(s.solvencyState, amount).toUint80();
        SafeTransferLib.safeTransferFrom(USDC, msg.sender, address(this), amount);
        emit Donated(msg.sender, amount, s.solvencyState.badDebt, s.feeFund.insurance);
    }

    function accrue(PerpStorage storage s, Env memory env) internal returns (Snapshot memory snap) {
        (snap.tick, snap.sqrtAmmPrice, snap.spots.ammPrice) = poolState(env.poolId);
        snap.spots.index = env.modules.beacon.index().toUint128();

        Rates memory lastRates = s.rates;
        uint256 dt = block.timestamp - lastRates.lastTouch;
        uint256 dtDays = dt.fullMulDiv(Q96, ONE_DAY);

        snap.emas = calcEmas(s.emas, snap.spots, env.emaWindow, dt);
        snap.markPrice = markPrice(env.modules.pricing, snap.spots, snap.emas);

        int256 fundingAccrued = lastRates.fundingPerDay.sFullMulDiv(dtDays.toInt256(), WAD, false);
        s.cumls.fundingX96 += fundingAccrued;
        s.cumls.fundingDivSqrtPX96 += fundingAccrued.sFullMulDiv(INT_Q96, snap.sqrtAmmPrice, false);

        uint256 dtDaysMultMark = dtDays.fullMulDiv(snap.markPrice, Q96);
        uint256 longUtilFeesAccrued = lastRates.longUtilFeePerDay.mulWad(dtDaysMultMark);
        uint256 shortUtilFeesAccrued = lastRates.shortUtilFeePerDay.mulWad(dtDaysMultMark);

        s.cumls.longUtilPaymentsX96 += longUtilFeesAccrued;
        s.cumls.shortUtilPaymentsX96 += shortUtilFeesAccrued;

        if (s.cap.long != 0) s.cumls.longUtilEarningsX96 += longUtilFeesAccrued.fullMulDiv(s.oi.long, s.cap.long);
        if (s.cap.short != 0) s.cumls.shortUtilEarningsX96 += shortUtilFeesAccrued.fullMulDiv(s.oi.short, s.cap.short);

        emit CumulativesAccrued(s.cumls);
    }

    function refreshRatesAndEmas(PerpStorage storage s, Env memory env, PricePair memory newSpots) internal {
        Rates memory newRates;

        uint256 dt = block.timestamp - s.rates.lastTouch;
        newRates.lastTouch = block.timestamp.toUint40();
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
        currEmas.ammPrice = ((prevEmas.ammPrice * alpha + spotObs.ammPrice * (WAD - alpha)) / WAD).toUint128();
        currEmas.index = ((prevEmas.index * alpha + spotObs.index * (WAD - alpha)) / WAD).toUint128();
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
        uint256 nonInsuranceFeeAmt = sr.protocolFeeAmt + sr.creatorFeeAmt;
        uint256 remainingNonInsuranceFees = socializeLoss(s.solvencyState, nonInsuranceFeeAmt);
        if (nonInsuranceFeeAmt != 0) {
            uint256 protocolFees = remainingNonInsuranceFees.fullMulDiv(sr.protocolFeeAmt, nonInsuranceFeeAmt);
            feeFund.protocolFees += protocolFees.toUint80();
            feeFund.creatorFees += (remainingNonInsuranceFees - protocolFees).toUint80();
        }
        feeFund.insurance += creditInsurance(s.solvencyState, sr.insuranceFeeAmt).toUint80();
        s.feeFund = feeFund;

        sr.totalFeeAmt = (sr.lpFeeAmt + sr.protocolFeeAmt + sr.creatorFeeAmt + sr.insuranceFeeAmt).toInt256();
    }

    function isHealthy(int256 equity, uint256 posVal, uint24 refMr) internal pure returns (bool) {
        return (equity <= 0 ? 0 : equity.toUint256().fullMulDiv(E6, posVal + 1)) >= refMr;
    }

    function calcCapacity(uint160 sqrtAmmPrice, uint160 sqrtPriceLower, uint160 sqrtPriceUpper, uint128 liquidity)
        internal
        pure
        returns (Capacity memory cap)
    {
        if (sqrtAmmPrice <= sqrtPriceLower) {
            cap.long = LiqAmts.getAmount0ForLiquidity(sqrtPriceLower, sqrtPriceUpper, liquidity).toUint128();
        } else if (sqrtAmmPrice < sqrtPriceUpper) {
            cap.long = LiqAmts.getAmount0ForLiquidity(sqrtAmmPrice, sqrtPriceUpper, liquidity).toUint128();
            cap.short = LiqAmts.getAmount0ForLiquidity(sqrtPriceLower, sqrtAmmPrice, liquidity).toUint128();
        } else {
            cap.short = LiqAmts.getAmount0ForLiquidity(sqrtPriceLower, sqrtPriceUpper, liquidity).toUint128();
        }
    }

    function checkUtilization(OpenInterest memory oi, Capacity memory cap) internal pure {
        if (oi.long > cap.long) revert LongUtilizationExceeded();
        if (oi.short > cap.short) revert ShortUtilizationExceeded();
    }

    function updateOpenInterest(PerpStorage storage s, int128 oldPerpDelta, int128 newPerpDelta) internal {
        OpenInterest memory openInterest = s.oi;

        if (oldPerpDelta > 0) openInterest.long -= oldPerpDelta.abs().toUint128();
        else if (oldPerpDelta < 0) openInterest.short -= oldPerpDelta.abs().toUint128();

        if (newPerpDelta > 0) openInterest.long += newPerpDelta.abs().toUint128();
        else if (newPerpDelta < 0) openInterest.short += newPerpDelta.abs().toUint128();

        checkUtilization(openInterest, s.cap);
        s.oi = openInterest;
        emit OpenInterestUpdated(openInterest);
    }

    function creditInsurance(SolvencyState storage solvency, uint256 originalAmt)
        internal
        returns (uint256 remainingAmt)
    {
        if (originalAmt == 0) return 0;

        uint256 debt = solvency.badDebt;
        if (debt == 0) return originalAmt;

        uint256 debtPayment = originalAmt > debt ? debt : originalAmt;
        solvency.badDebt = (debt - debtPayment).toUint128();

        remainingAmt = originalAmt - debtPayment;
    }

    function accountBadDebt(PerpStorage storage s, int256 equity) internal returns (uint256 remainingEquity) {
        if (equity >= 0) return equity.toUint256();
        remainingEquity = 0;

        uint256 badDebt = equity.abs();
        uint256 insurance = s.feeFund.insurance;
        if (badDebt <= insurance) {
            s.feeFund.insurance -= badDebt.toUint80();
            return 0;
        }

        s.feeFund.insurance = 0;
        s.solvencyState.badDebt += (badDebt - insurance).toUint128();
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

        solvency.badDebt -= fee.toUint128();

        emit LossSocialized(originalAmt, fee, solvency.badDebt);
        return originalAmt - fee;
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

        uint256 liquidityVal = perps.fullMulDivN(markP, Q96_RES) + usd;
        int256 residualVal = delta.amount0().sFullMulDiv(markP.toInt256(), Q96, false) + delta.amount1();
        posVal = liquidityVal;
        unrealizedPnl = liquidityVal.toInt256() + residualVal;
    }

    function valPnl(Delta delta, uint256 markP) internal pure returns (uint256 posVal, int256 unrealizedPnl) {
        int256 perpVal = delta.amount0().sFullMulDiv(markP.toInt256(), Q96, false);
        posVal = perpVal.abs();
        unrealizedPnl = perpVal + delta.amount1();
    }

    function makerFeesAccrued(
        PerpStorage storage s,
        Position memory pos,
        Maker memory maker,
        MakerFunding memory makerFunding,
        uint160 sqrtPriceL,
        uint160 sqrtPriceU
    ) internal view returns (MakerTimeFees memory timeFees) {
        int256 baseFunding = pos.delta.amount0().sFullMulDiv(s.cumls.fundingX96 - pos.lastCumlFundingX96, Q96, true);

        int256 perpAmtBelow = LiqAmts.getAmount0ForLiquidity(sqrtPriceL, sqrtPriceU, maker.liquidity).toInt256();
        int256 fundingBelow =
            perpAmtBelow.sFullMulDiv(makerFunding.belowX96 - maker.lastCumlFunding.belowX96, Q96, true);

        int256 fundingDivSqrtAmmPriceX96 =
            makerFunding.divSqrtPriceWithinX96 - maker.lastCumlFunding.divSqrtPriceWithinX96;
        int256 deltaCumlFundingWithinX96 = makerFunding.withinX96 - maker.lastCumlFunding.withinX96;
        int256 fundingDivSqrtUpperX96 = deltaCumlFundingWithinX96.sFullMulDiv(INT_Q96, sqrtPriceU, false);
        int256 fundingWithin =
            maker.liquidity.toInt256().sFullMulDiv(fundingDivSqrtAmmPriceX96 - fundingDivSqrtUpperX96, Q96, true);

        timeFees.funding = baseFunding + fundingBelow + fundingWithin;

        timeFees.longUtil =
            maker.capacity.long.fullMulDiv(s.cumls.longUtilEarningsX96 - maker.lastLongUtilEarningsX96, Q96);
        timeFees.shortUtil =
            maker.capacity.short.fullMulDiv(s.cumls.shortUtilEarningsX96 - maker.lastShortUtilEarningsX96, Q96);

        timeFees.total = timeFees.funding - (timeFees.longUtil + timeFees.shortUtil).toInt256();
    }

    function takerFeesAccrued(PerpStorage storage s, Taker memory taker, Position memory pos)
        internal
        view
        returns (int256 total, int256 funding, uint256 util)
    {
        int256 perpDelta = pos.delta.amount0();
        funding = perpDelta.sFullMulDiv(s.cumls.fundingX96 - pos.lastCumlFundingX96, Q96, true);
        if (perpDelta > 0) {
            util = perpDelta.abs().fullMulDivUp(s.cumls.longUtilPaymentsX96 - taker.lastLongUtilPaymentsX96, Q96);
        } else if (perpDelta < 0) {
            util = perpDelta.abs().fullMulDivUp(s.cumls.shortUtilPaymentsX96 - taker.lastShortUtilPaymentsX96, Q96);
        }

        total = funding + util.toInt256();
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
                tickInfo.cumlFundingOppX96 = s.cumls.fundingX96 - tickInfo.cumlFundingOppX96;
                tickInfo.cumlFundingDivSqrtPOppX96 = s.cumls.fundingDivSqrtPX96 - tickInfo.cumlFundingDivSqrtPOppX96;
            }
            if (zeroForOne) tick--;
        }

        if (startingTick != endingTick) emit TicksCrossed(startingTick, endingTick, zeroForOne);
    }

    function makerCumlFunding(PerpStorage storage s, int24 lowerTick, int24 upperTick, int24 currentTick)
        internal
        view
        returns (MakerFunding memory makerFunding)
    {
        TickInfo storage tickLower = s.ticks[lowerTick];
        TickInfo storage tickUpper = s.ticks[upperTick];

        int256 cumlFundingDivSqrtPBelowLowerX96;
        int256 cumlFundingBelowUpperX96;
        int256 cumlFundingDivSqrtPBelowUpperX96;

        if (currentTick >= lowerTick) {
            makerFunding.belowX96 = tickLower.cumlFundingOppX96;
            cumlFundingDivSqrtPBelowLowerX96 = tickLower.cumlFundingDivSqrtPOppX96;
        } else {
            makerFunding.belowX96 = s.cumls.fundingX96 - tickLower.cumlFundingOppX96;
            cumlFundingDivSqrtPBelowLowerX96 = s.cumls.fundingDivSqrtPX96 - tickLower.cumlFundingDivSqrtPOppX96;
        }

        if (currentTick >= upperTick) {
            cumlFundingBelowUpperX96 = tickUpper.cumlFundingOppX96;
            cumlFundingDivSqrtPBelowUpperX96 = tickUpper.cumlFundingDivSqrtPOppX96;
        } else {
            cumlFundingBelowUpperX96 = s.cumls.fundingX96 - tickUpper.cumlFundingOppX96;
            cumlFundingDivSqrtPBelowUpperX96 = s.cumls.fundingDivSqrtPX96 - tickUpper.cumlFundingDivSqrtPOppX96;
        }

        makerFunding.withinX96 = cumlFundingBelowUpperX96 - makerFunding.belowX96;
        makerFunding.divSqrtPriceWithinX96 = cumlFundingDivSqrtPBelowUpperX96 - cumlFundingDivSqrtPBelowLowerX96;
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
        ammPriceX96 = sqrtAmmPriceX96.fullMulDivN(sqrtAmmPriceX96, Q96_RES).toUint128();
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
        if (add) {
            nextCapacity.long += cap.long;
            nextCapacity.short += cap.short;
        } else {
            nextCapacity.long -= cap.long;
            nextCapacity.short -= cap.short;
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

        s.solvencyState.totalMargin = (s.solvencyState.totalMargin.toInt256() + marginDelta).toUint256().toUint128();
        emit MarginTransferred(marginDelta, s.solvencyState.totalMargin);
    }
}
