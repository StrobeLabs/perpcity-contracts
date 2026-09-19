// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import "./Errors.sol";
import "./Events.sol";
import "./Constants.sol";
import "./Structs.sol";
import {PerpAmmLogic} from "./PerpAmmLogic.sol";
import {PerpFundingLogic} from "./PerpFundingLogic.sol";
import {IWithdrawalController} from "../interfaces/IWithdrawalController.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SignedFixedPointMathLib} from "./SignedFixedPointMathLib.sol";
import {SafeBeaconIndex} from "./SafeBeaconIndex.sol";
import {BalanceDelta as Delta, toBalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {LiquidityAmounts as LiqAmts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {ModifyLiquidityParams as LiqParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

/// @dev OVERVIEW
/// This library contains the core accounting, AMM, and risk logic for a single perp market. It is stateless: Perp owns
/// persistent storage, position ownership records, admin controls, and the Uniswap V4 unlock callback, while this
/// library mutates PerpStorage through a storage pointer; the pool id is passed in because a delegatecalled library
/// cannot read Perp's immutables.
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
/// balance is settled into margin. If residual perp exposure remains, the position record is kept and converts into a
/// taker position with taker margin ratios; otherwise the position closes and Perp clears its ownership record.
///
/// @dev TAKER POSITIONS
/// Takers use AMM swaps to buy or sell perp exposure. Positive perp delta is long exposure; negative perp delta is
/// short exposure. Taker open interest is updated from the position's signed perp balance and must remain within maker
/// supplied capacity. Amount limits bound the USD paid on buys or received on sells, and maxTotalFee bounds swap fees.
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
/// Funding uses a separate Q96 base ledger so V4's integer principal rounding cannot turn fragmented maker liquidity
/// into unfunded claims. Aggregate maker inventory is tracked through swaps and any residual is lazily reconciled over
/// active maker liquidity; settlement rounds toward positive assessments, so quote-atom dust remains protocol-side.
///
/// @dev FEES AND SOLVENCY
/// Taker swaps pay fees on absolute USD volume. The backing pool is created with a zero LP fee, so no fee is charged
/// or donated through Uniswap: LP fees are taken in USDC out of taker margin and credited to in-range makers through
/// the market's own cumls.lpFeeGrowthGlobalX128 accumulator. The LP-fee base is replayed per swap segment
/// (PerpTickLogic.accrueLpFeeGrowth) with V4's own token1 rounding, up for the input a buy pays and down for the
/// output a sell receives, so the segment bases sum to the swap's |amount1|, the volume the other fees are charged
/// on. Creator and protocol fees accrue in FeeFund, while insurance fees first repay outstanding bad debt before
/// rebuilding insurance. The protocol fee used for a swap is the value cached in PerpStorage, synced by Perp from
/// ProtocolFeeManager.
///
/// If a closed or liquidated position has negative equity, insurance covers the loss first and any remainder becomes
/// bad debt. While bad debt exists, outgoing margin and fee payouts are socialized by charging a recapitalization
/// amount against payouts. An opening taker's deposit and a positive adjustTaker marginDelta are credited to
/// totalMargin before that same transaction's creator and protocol swap fees are socialized, so the claim base
/// includes the incoming collateral. New insurance inflows repay bad debt before increasing the insurance balance.
///
/// @dev MARGIN RATIOS, LIQUIDATIONS & BACKSTOPS
/// Margin ratios are live values, never persisted on positions: every gate — open, adjustment, conversion,
/// liquidation and backstop eligibility, previews — reads the applicable maker or taker tuple from the MarginRatios
/// module at the start of the action and uses that same tuple throughout. Ratio updates therefore apply immediately
/// to all outstanding positions, which is why the module must timelock its updates and the market governor must be a
/// delayed authority (see IMarginRatios LIVE SEMANTICS).
///
/// Voluntary opens and adjustments pass one exposure-aware gate (checkActionHealth) after all fees and funding are
/// settled, with pre- and post-action health measured at the same frozen snapshot mark so the comparison isolates
/// the requested action from price movement. An action is allowed when post-action health meets the live initial
/// margin ratio, or — as a repair — when it creates no new exposure, does not withdraw margin without reducing
/// exposure, and leaves health no worse. New exposure means opening from zero, flipping taker side, growing the
/// absolute taker perp balance, or adding maker liquidity. The repair comparison uses ordinary settled equity,
/// preserves its sign, and compares exact cross-multiplied ratios rather than E6-rounded values. The initial-margin
/// branch instead uses cash-backed admission equity (admissionEquity): settled margin plus only the negative part of
/// the post-action unrealized PnL. Unrealized profit is never initial-margin collateral, whichever action created it
/// and however many calls ago, so a dislocated AMM cannot mint opening collateral and splitting an open across calls
/// cannot launder the first call's basis into the next; losses always count. Voluntary maker-to-taker conversion
/// applies the same admission equity against the taker initial ratio. Full closes settle normally, outside the gate.
///
/// Liquidation is permissionless once a position falls below the liquidation threshold and pays the liquidator a fee
/// from position margin. Maker fees apply to value removed, excluding PnL lost to V4 withdrawal rounding; residual
/// exposure is charged only if later liquidated as a taker. Backstopping is permissionless once a position falls below
/// the backstop threshold; the backstopper adds margin, must restore the position above the liquidation threshold,
/// and has the position reassigned to them by Perp. A full liquidation that pays residual equity to a position owner
/// may revert if that owner cannot receive USDC; such positions can still become eligible for backstopping once they
/// fall below the backstop threshold.
///
/// The backstop restoration gate checks full equity against the liquidation margin ratio, whereas liquidation
/// eligibility subtracts the prospective liquidation fee from equity first. The gate is therefore a floor, not a
/// safety guarantee: a minimum-accepted backstop can be liquidatable in the very next transaction, and backstoppers
/// are responsible for sizing the added margin above the liquidation margin ratio plus the liquidation fee if they
/// intend to hold.
///
/// Taker liquidation eligibility subtracts only the explicit (nominal) liquidation fee from equity; the forced close
/// then also charges swap fees on the closed volume and realizes slippage, all from position margin. The fee actually
/// paid is min(nominal, max(post-action equity, 0)) and cannot itself consume insurance or mint bad debt. Eligibility
/// therefore lags a fee-inclusive health measure by up to the swap-fee rate times position value, and the taker
/// liquidation margin ratio is the buffer that must absorb these closing costs: modules must set it comfortably above
/// the total swap-fee rate plus a slippage allowance, or boundary liquidations can realize bad debt.
///
/// A maker liquidation that leaves residual exposure converts the position into a taker whose forced close still
/// pays swap fees and slippage from margin. Every maker liquidation step, partial or full, therefore caps its fee at
/// the equity above the residual's taker liquidation buffer (live taker liquidation ratio times the residual's value
/// at mark); inside that buffer the fee is zero, so neither a conversion nor a chain of partials can consume it.
///
/// Partial taker liquidation compares pre and post-health using the same snap.markPrice. The liquidation swap may
/// refresh AMM rate but does not evaluate the remaining exposure using the latest price.
///
/// Risk checks also enforce utilization bounds, physical close-capacity bounds, and price-impact bounds. Trades or
/// liquidity removals revert if they would leave taker open interest above available capacity. Swaps revert if the
/// post-swap AMM price is outside the sqrt-price bounds returned by the PriceImpact module, relaxed on whichever side
/// excludes the pre-swap price so that an AMM stranded outside the band can still converge on the mark (see
/// IPriceImpact).
///
/// @dev PHYSICAL CLOSE CAPACITY
/// Stored capacity keeps each range's add-time classification, so after the AMM moves, fresh wrong-direction
/// liquidity could replace the stored number of a range that physically backs an existing close. A separate X64
/// ledger therefore tracks the perp the pool can actually execute in each closing direction: maker liquidity changes
/// credit or debit their contribution classified at the current AMM price, and every taker swap rotates its filled
/// amount between the two directions. After every pool mutation and OI change, both sides of open interest must stay
/// within the ledger (checkPhysicalCapacity) or the action reverts. Stored capacity remains the utilization-economics
/// limit, and closes always pass on their own side because the rotation credits exactly what they consume in OI.
///
/// That guarantee covers the checks, not the fill: V4 rounds each swap segment in the pool's favour, so
/// executable short-close (buy) depth can sit a few atoms below shortCloseX64 (a gap that grows with swap count),
/// while the long-close (sell) side is only ever understated. A full short close or liquidation at exact
/// oi.short == floor(shortCloseX64) can then fail its all-or-nothing fill; closing a few atoms less, or adding
/// a sliver of above-price liquidity, restores it.
///
/// @dev TRUST ASSUMPTIONS
/// Modules are trusted market configuration. A malicious or misconfigured module can affect mark price, funding,
/// utilization fees, swap fees, margin requirements, liquidation eligibility, and whether trades are accepted.

library PerpLogic {
    using FixedPointMathLib for *;
    using SignedFixedPointMathLib for *;
    using SafeCastLib for *;
    using SafeTransferLib for address;

    function openMaker(PerpStorage storage s, PoolId poolId, OpenMakerParams calldata p)
        external
        returns (uint256 posId)
    {
        if (p.margin < MIN_OPENING_MARGIN) revert MarginTooLow();
        if (p.tickLower < MIN_TICK || p.tickUpper > MAX_TICK) revert TicksOutOfBounds();
        if (p.liquidity == 0) revert ZeroLiquidity();
        posId = s.nextPosId++;

        Snapshot memory snap = accrue(s, poolId);

        if (!isTickInitialized(poolId, p.tickLower)) initTick(s, p.tickLower, snap.tick);
        if (!isTickInitialized(poolId, p.tickUpper)) initTick(s, p.tickUpper, snap.tick);

        Delta delta = modifyLiq(posId, p.tickLower, p.tickUpper, p.liquidity.toInt128());
        checkMakerAmountLimits(p.liquidity.toInt128(), delta, p.maxAmt0In, p.maxAmt1In);

        uint160 sqrtPl = TickMath.getSqrtPriceAtTick(p.tickLower);
        uint160 sqrtPu = TickMath.getSqrtPriceAtTick(p.tickUpper);

        (uint256 longX64, uint256 shortX64) = calcCapacityX64(snap.sqrtAmmPrice, sqrtPl, sqrtPu, p.liquidity);
        Capacity memory cap = Capacity((longX64 >> 64).toUint128(), (shortX64 >> 64).toUint128());
        checkCapacityIncrement(cap);
        updateCapacity(s, cap, true);
        updatePhysicalCapacity(s, longX64, shortX64, true);

        Position memory pos =
            Position({delta: delta, margin: p.margin, lastCumlFundingX96: s.cumls.fundingX96, fundingBaseX96: 0});
        pos.fundingBaseX96 += PerpFundingLogic.changeLiquidity(
            s.fundingState, snap.sqrtAmmPrice, sqrtPl, sqrtPu, p.liquidity.toInt128()
        );
        s.positions[posId] = pos;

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
            lastCumlFunding: makerCumlFunding(s, p.tickLower, p.tickUpper, snap.tick),
            lastFundingCorrectionX128: s.cumls.fundingCorrectionX128
        });

        (uint256 val, int256 pnl) = valPnl(delta, snap.sqrtAmmPrice, sqrtPl, sqrtPu, p.liquidity, snap.markPrice);
        (uint24 initMr,,) = s.modules.marginRatios.makerMarginRatios();
        // There is no prior position to repair, so only the admission branch applies.
        checkActionHealth({
            initMr: initMr,
            repairEligible: false,
            preEquity: 0,
            preVal: 0,
            postMargin: p.margin.toInt256(),
            postPnl: pnl,
            postVal: val
        });

        refreshRatesAndEmas(s, snap.spots, snap.emas);
        transferMargin(s, p.margin.toInt128(), address(this));
        emit MakerOpened(posId, p.holder);
    }

    function adjustMaker(PerpStorage storage s, PoolId poolId, AdjustMakerParams calldata p, address owner)
        external
        returns (bool burn)
    {
        Position memory pos = s.positions[p.posId];
        Maker memory maker = s.makers[p.posId];

        Snapshot memory snap = accrue(s, poolId);
        uint128 oldLiquidity = maker.liquidity;

        uint256 lpFeeGrowthInsideX128 = lpFeeGrowthInside(s, maker.tickLower, maker.tickUpper, snap.tick);
        uint256 lpFees = makerLpFeesAccrued(maker, lpFeeGrowthInsideX128);

        Delta delta = modifyLiq(p.posId, maker.tickLower, maker.tickUpper, p.liquidityDelta);
        checkMakerAmountLimits(p.liquidityDelta, delta, p.amt0Limit, p.amt1Limit);

        uint160 sqrtPl = TickMath.getSqrtPriceAtTick(maker.tickLower);
        uint160 sqrtPu = TickMath.getSqrtPriceAtTick(maker.tickUpper);

        MakerFunding memory makerFunding = makerCumlFunding(s, maker.tickLower, maker.tickUpper, snap.tick);
        MakerTimeFees memory timeFees = makerFeesAccrued(s, pos, maker, makerFunding, sqrtPl, sqrtPu);

        int256 preSettledMargin;
        unchecked {
            preSettledMargin = pos.margin.toInt256() + lpFees.toInt256() - timeFees.total;
        }
        Delta oldDelta = pos.delta;

        unchecked {
            pos.margin = (preSettledMargin + p.marginDelta).toUint256().toUint128();
        }
        pos.delta = oldDelta + delta;
        pos.lastCumlFundingX96 = s.cumls.fundingX96;

        unchecked {
            maker.liquidity = (oldLiquidity.toInt128() + p.liquidityDelta).toUint256().toUint128();
        }
        maker.lastLongUtilEarningsX96 = s.cumls.longUtilEarningsX96;
        maker.lastShortUtilEarningsX96 = s.cumls.shortUtilEarningsX96;
        maker.lastCumlFunding = makerFunding;
        maker.lastFundingCorrectionX128 = s.cumls.fundingCorrectionX128;
        maker.lastLpFeeGrowthInsideX128 = lpFeeGrowthInsideX128;

        pos.fundingBaseX96 += PerpFundingLogic.changeLiquidity(
            s.fundingState, snap.sqrtAmmPrice, sqrtPl, sqrtPu, p.liquidityDelta
        );

        if (p.liquidityDelta > 0) {
            (uint256 longX64, uint256 shortX64) =
                calcCapacityX64(snap.sqrtAmmPrice, sqrtPl, sqrtPu, p.liquidityDelta.abs().toUint128());
            // reject on the increment's own whole-atom part so dust additions cannot ride remainder carry
            checkCapacityIncrement(Capacity((longX64 >> 64).toUint128(), (shortX64 >> 64).toUint128()));
            updateCapacity(s, creditCapacityX64(maker, longX64, shortX64), true);
            updatePhysicalCapacity(s, longX64, shortX64, true);
        } else if (p.liquidityDelta < 0) {
            uint128 removedLiquidity = p.liquidityDelta.abs().toUint128();
            updateCapacity(s, prorateCapacityX64(maker, removedLiquidity, oldLiquidity), false);
            (uint256 longX64, uint256 shortX64) = calcCapacityX64(snap.sqrtAmmPrice, sqrtPl, sqrtPu, removedLiquidity);
            updatePhysicalCapacity(s, longX64, shortX64, false);
        }

        if (p.marginDelta < 0 && pos.margin.toInt256() < INT_MIN_OPENING_MARGIN) revert MarginTooLow();
        transferMargin(s, p.marginDelta, msg.sender);

        if (maker.liquidity != 0) {
            (uint256 preVal, int256 prePnl) =
                valPnl(oldDelta, snap.sqrtAmmPrice, sqrtPl, sqrtPu, oldLiquidity, snap.markPrice);
            (uint256 val, int256 pnl) =
                valPnl(pos.delta, snap.sqrtAmmPrice, sqrtPl, sqrtPu, maker.liquidity, snap.markPrice);
            (uint24 initMr,,) = s.modules.marginRatios.makerMarginRatios();
            // Adding liquidity creates new maker exposure, and a withdrawal without a liquidity reduction is
            // not a repair; both must meet the live initial ratio outright.
            bool repairEligible = p.liquidityDelta < 0 || (p.liquidityDelta == 0 && p.marginDelta >= 0);
            checkActionHealth({
                initMr: initMr,
                repairEligible: repairEligible,
                preEquity: preSettledMargin + prePnl,
                preVal: preVal,
                postMargin: pos.margin.toInt256(),
                postPnl: pnl,
                postVal: val
            });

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
            deleteTicks(s, poolId, maker.tickLower, maker.tickUpper);

            if (pos.delta.amount0() != 0) {
                // Conversions re-enter the taker book, so settled margin must meet the same opening
                // floor as openTaker; otherwise fee-eroded makers could mint sub-floor taker dust
                // that consumes OI capacity but is uneconomic to liquidate or backstop. The maker
                // can top up past the floor with a positive marginDelta in this same call.
                if (pos.margin < MIN_OPENING_MARGIN) revert MarginTooLow();
                // The quote leg stays in the taker delta (as for any taker) so the health gate
                // values the full residual position; folding it into margin demanded quote
                // prepayment even when the perp leg left the position solvent. A conversion admits
                // a new taker position, so it is held to the same cash-backed admission equity as
                // a taker open: the residual inventory's unrealized profit cannot be its collateral.
                (uint256 val, int256 pnl) = valPnl(pos.delta, snap.markPrice);
                int256 takerAdmissionEquity = admissionEquity(pos.margin.toInt256(), pnl);
                (uint24 takerInitMr,,) = s.modules.marginRatios.takerMarginRatios();
                require(isHealthy(takerAdmissionEquity, val, takerInitMr), MarginRatioTooLow());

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
                PerpFundingLogic.clearBase(s.fundingState, pos);
                delete s.positions[p.posId];
            }

            delete s.makers[p.posId];
        }

        refreshRatesAndEmas(s, snap.spots, snap.emas);
    }

    function openTaker(PerpStorage storage s, PoolId poolId, OpenTakerParams calldata p)
        external
        returns (uint256 posId)
    {
        if (p.margin < MIN_OPENING_MARGIN) revert MarginTooLow();
        if (p.perpDelta == 0) revert ZeroDelta();
        posId = s.nextPosId++;

        // The post-open OI is fully determined by p.perpDelta, so capacity-exceeding opens are
        // rejected before paying for the swap. Exact: nothing before updateOpenInterest changes
        // oi or cap, and the swap fills perpDelta all-or-nothing. The post-swap check in
        // updateOpenInterest remains the authoritative state update.
        checkUtilization(nextOpenInterest(s.oi, 0, p.perpDelta), s.cap);

        Snapshot memory snap = accrue(s, poolId);

        // Transfer margin to this protocol.
        transferMargin(s, p.margin.toInt128(), address(this));

        SwapResult memory sr = PerpAmmLogic.swap(s, poolId, p.perpDelta, snap);
        checkTakerAmountLimits(sr.delta, p.amt1Limit);
        if (sr.totalFeeAmt.toUint256() > p.maxTotalFee) revert MaxTotalFeeExceeded();

        applyTakerSwapState(s, snap, 0, sr.delta.amount0(), sr);

        int256 netMargin;
        unchecked {
            netMargin = p.margin.toInt256() - sr.totalFeeAmt;
        }
        if (netMargin < INT_MIN_OPENING_MARGIN) revert MarginTooLow();

        Position memory pos = Position({
            delta: sr.delta,
            margin: netMargin.toUint256().toUint128(),
            lastCumlFundingX96: s.cumls.fundingX96,
            fundingBaseX96: 0
        });
        PerpFundingLogic.changeBase(s.fundingState, pos, int256(sr.delta.amount0()) * INT_Q96);
        s.positions[posId] = pos;
        s.takers[posId] = currentTaker(s);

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
        emit TakerOpened(posId, p.holder, p.margin, sr);
    }

    function adjustTaker(PerpStorage storage s, PoolId poolId, AdjustTakerParams calldata p, address owner)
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

        Snapshot memory snap = accrue(s, poolId);

        if (p.marginDelta > 0) transferMargin(s, p.marginDelta, msg.sender);

        SwapResult memory sr = PerpAmmLogic.swap(s, poolId, p.perpDelta, snap);
        checkTakerAmountLimits(sr.delta, p.amt1Limit);
        if (sr.totalFeeAmt.toUint256() > p.maxTotalFee) revert MaxTotalFeeExceeded();

        int128 oldPerpBalance = pos.delta.amount0();
        Delta netDelta = pos.delta + sr.delta;
        applyTakerSwapState(s, snap, oldPerpBalance, netDelta.amount0(), sr);

        (int256 accruedFees, int256 funding, uint256 util) = takerFeesAccrued(s, taker, pos);
        int256 preSettledMargin;
        int256 netMargin;
        unchecked {
            preSettledMargin = pos.margin.toInt256() - accruedFees;
            netMargin = preSettledMargin + p.marginDelta - sr.totalFeeAmt;
        }
        removeSwapFeesFromMargin(s, sr);

        (uint256 preVal, int256 prePnl) = valPnl(pos.delta, snap.markPrice);

        pos.delta = netDelta;
        pos.lastCumlFundingX96 = s.cumls.fundingX96;
        PerpFundingLogic.changeBase(s.fundingState, pos, int256(sr.delta.amount0()) * INT_Q96);
        taker = currentTaker(s);

        if (p.marginDelta < 0 && netMargin < INT_MIN_OPENING_MARGIN) revert MarginTooLow();
        if (p.marginDelta <= 0) transferMargin(s, p.marginDelta, msg.sender);

        if (pos.delta.amount0() != 0) {
            if (netMargin < 0) revert NegativeMargin();
            pos.margin = netMargin.toUint256().toUint128();

            (uint256 val, int256 pnl) = valPnl(netDelta, snap.markPrice);
            (uint24 initMr,,) = s.modules.marginRatios.takerMarginRatios();
            // Any new exposure requires the live initial ratio, and so does a withdrawal that does not
            // shrink the perp balance; only genuine repairs may ride the health-non-worsening branch.
            bool repairEligible = !createsNewExposure(oldPerpBalance, netDelta.amount0())
                && (p.marginDelta >= 0 || netDelta.amount0().abs() < oldPerpBalance.abs());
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
            s.takers[p.posId] = taker;
            emit TakerAdjusted(p.posId, owner, p.marginDelta, sr, funding, util);
        } else {
            int256 equity;
            unchecked {
                equity = netMargin + netDelta.amount1();
            }
            if (equity < 0) revert NegativeEquity();
            closeTaker(s, pos, msg.sender, p.posId, equity.toUint256());
            burn = true;
            emit TakerClosed(p.posId, owner, p.marginDelta, sr, funding, util);
        }
    }

    function touch(PerpStorage storage s, PoolId poolId) external {
        Snapshot memory snap = accrue(s, poolId);
        refreshRatesAndEmas(s, snap.spots, snap.emas);
    }

    function donate(PerpStorage storage s, uint128 amount) external {
        checkTvlCap(s, amount);
        uint256 insuranceCredit = PerpAmmLogic.creditInsurance(s.solvencyState, amount);
        uint256 debtPayment;
        unchecked {
            // creditInsurance returns the portion left after bad-debt repayment, so this subtraction is bounded.
            debtPayment = amount - insuranceCredit;
            s.feeFund.insurance += insuranceCredit.toUint80();
        }
        // Unlike swap fees, donations are fresh collateral that is not already represented in totalMargin.
        // The portion replacing bad debt therefore becomes active collateral backing restored claims.
        s.solvencyState.totalMargin += debtPayment.toUint128();
        USDC.safeTransferFrom(msg.sender, address(this), amount);
        emit Donated(msg.sender, amount, s.solvencyState.badDebt, s.feeFund.insurance);
    }

    function accrue(PerpStorage storage s, PoolId poolId) public returns (Snapshot memory snap) {
        return accrue(s, poolId, SafeBeaconIndex.read(s.modules.beacon, s.latency));
    }

    function accrue(PerpStorage storage s, PoolId poolId, uint128 index) public returns (Snapshot memory snap) {
        Cumulatives memory cumls;
        (snap, cumls) = previewAccrue(s, poolId, index);
        s.cumls = cumls;
        emit CumulativesAccrued(cumls);
    }

    /// @dev View core of accrue: computes the snapshot and the cumulatives accrued to the current block in memory,
    /// without touching storage. accrue applies the result; previewPosition reads it to settle pending fees, so
    /// previews and write-path settlement share the same lazy-accrual math by construction.
    function previewAccrue(PerpStorage storage s, PoolId poolId)
        internal
        view
        returns (Snapshot memory snap, Cumulatives memory cumls)
    {
        (snap, cumls) = previewAccrue(s, poolId, SafeBeaconIndex.read(s.modules.beacon, s.latency));
    }

    function previewAccrue(PerpStorage storage s, PoolId poolId, uint128 index)
        private
        view
        returns (Snapshot memory snap, Cumulatives memory cumls)
    {
        (snap.tick, snap.sqrtAmmPrice, snap.spots.ammPrice) = PerpAmmLogic.poolState(poolId);
        snap.spots.index = index;

        Rates memory lastRates = s.rates;
        uint256 dt;
        unchecked {
            dt = block.timestamp - lastRates.lastTouch;
        }
        uint256 dtDays = dt.fullMulDiv(Q96, ONE_DAY);

        snap.emas = calcEmas(s.emas, snap.spots, s.emaWindow, dt);
        snap.markPrice = markPrice(s.modules.pricing, snap.spots, snap.emas);

        cumls = s.cumls;

        // Lazy accrual applies the previously cached rates to the full elapsed interval. Newly observed beacon/index
        // values affect EMAs, mark price, and the next cached funding rate, but do not split funding for this interval.
        int256 fundingAccrued = lastRates.fundingPerDay.sFullMulDiv(dtDays.toInt256(), WAD, false);
        FundingState memory fundingState = s.fundingState;
        PerpFundingLogic.accrue(fundingState, cumls, fundingAccrued, snap.sqrtAmmPrice);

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

    function refreshRatesAndEmas(PerpStorage storage s, PricePair memory newSpots, PricePair memory newEmas) public {
        Rates memory newRates;

        newRates.lastTouch = uint40(block.timestamp);
        s.emas = newEmas;
        newRates.lastMark = markPrice(s.modules.pricing, newSpots, s.emas);

        // Utilization is intentionally floored to E6 precision before it reaches the fees module. The discarded
        // fraction is strictly less than one ppm, and positive utilization below one ppm is represented as zero.
        uint256 longUtil = s.cap.long == 0 ? type(uint24).max : s.oi.long.fullMulDiv(E6, s.cap.long);
        uint256 shortUtil = s.cap.short == 0 ? type(uint24).max : s.oi.short.fullMulDiv(E6, s.cap.short);

        (newRates.longUtilFeePerDay, newRates.shortUtilFeePerDay) = s.modules.fees.utilFees(longUtil, shortUtil);
        newRates.fundingPerDay = s.modules.funding.funding(newSpots, s.emas, newRates.lastMark);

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

    /// @dev Caps the liquidation fee at remaining positive equity.
    function capLiqFee(uint256 nominalReward, int256 equityBeforeReward) internal pure returns (uint256 paid) {
        if (equityBeforeReward <= 0) return 0;

        uint256 availableEquity = equityBeforeReward.toUint256();
        return nominalReward < availableEquity ? nominalReward : availableEquity;
    }

    /// @dev Maker value removed, excluding PnL lost solely because V4 floors each principal withdrawal.
    function makerLiqFeeBase(uint256 valBefore, int256 pnlBefore, uint256 valAfter, int256 pnlAfter)
        internal
        pure
        returns (uint256 feeBase)
    {
        feeBase = valBefore.zeroFloorSub(valAfter);
        if (pnlBefore > pnlAfter) {
            unchecked {
                feeBase = feeBase.zeroFloorSub((pnlBefore - pnlAfter).toUint256());
            }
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

    /// @dev Partial-liq improvement is an exact signed equity/value ratio, not a 1e6-bucket compare.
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

    /// @dev Whether a voluntary taker adjustment creates new exposure: opening from flat, flipping side, or
    /// increasing the absolute perp balance. A side flip always counts, even when the new balance is smaller,
    /// because it is a new position on the opposite side.
    function createsNewExposure(int256 oldPerpBalance, int256 newPerpBalance) internal pure returns (bool) {
        if (newPerpBalance == 0) return false;
        if (oldPerpBalance == 0 || (oldPerpBalance < 0) != (newPerpBalance < 0)) return true;
        return newPerpBalance.abs() > oldPerpBalance.abs();
    }

    /// @dev Cash-backed equity for initial-margin admission: settled margin plus only the negative part of the
    /// unrealized PnL. Unrealized profit — mark-versus-execution basis included — is never initial-margin
    /// collateral, so admission is path independent: it depends only on the resulting position, never on how many
    /// calls built it. Liquidation, backstop, and repair gates keep using full economic equity (margin + PnL).
    function admissionEquity(int256 settledMargin, int256 pnl) internal pure returns (int256) {
        unchecked {
            return pnl < 0 ? settledMargin + pnl : settledMargin;
        }
    }

    /// @dev The exposure-aware health gate for every voluntary open and adjustment (see MARGIN RATIOS docs). All
    /// inputs are measured at the action's frozen snapshot mark. postMargin and postPnl are the settled margin and
    /// unrealized PnL of the resulting position: the initial-margin branch admits on admissionEquity(postMargin,
    /// postPnl), while the repair branch compares ordinary economic equity. Opens pass repairEligible = false —
    /// there is no prior position to repair — which makes the pre-action inputs irrelevant.
    function checkActionHealth(
        uint24 initMr,
        bool repairEligible,
        int256 preEquity,
        uint256 preVal,
        int256 postMargin,
        int256 postPnl,
        uint256 postVal
    ) internal pure {
        if (isHealthy(admissionEquity(postMargin, postPnl), postVal, initMr)) return;
        if (repairEligible && healthNotWorse(preEquity, preVal, postMargin + postPnl, postVal)) return;
        revert MarginRatioTooLow();
    }

    /// @dev Exact signed comparison equityAfter / valAfter >= equityBefore / valBefore, cross-multiplied through
    /// fullMulDiv's 512-bit intermediate: flooring the quotient is harmless against an integer threshold
    /// (floor(a * b / d) >= c if a * b >= c * d), so E6 rounding cannot mask a health decrease, and non-positive
    /// equity keeps its ordering instead of being floored to zero. A zero value falls back to 1 — the same
    /// convention as isHealthy and healthImproved, defining a valueless position's health as its bare equity — so a
    /// zero denominator cannot vacuously satisfy the comparison. fullMulDiv reverts if the quotient itself exceeds
    /// uint256, which requires magnitudes far beyond any real market; that failure is a revert, never a wrong
    /// comparison.
    function healthNotWorse(int256 equityBefore, uint256 valBefore, int256 equityAfter, uint256 valAfter)
        internal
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
        Snapshot memory snap,
        int128 oldPerpDelta,
        int128 newPerpDelta,
        SwapResult memory sr
    ) internal {
        updateOpenInterest(s, oldPerpDelta, newPerpDelta);
        PricePair memory newSpots = PricePair(uint128(sr.ammPrice), snap.spots.index);
        refreshRatesAndEmas(s, newSpots, snap.emas);
    }

    function removeSwapFeesFromMargin(PerpStorage storage s, SwapResult memory sr) internal {
        // Only fees that became live fee-fund claims leave the margin-backing pool; the portion
        // that repaid bad debt stays in the system. Checked so an accounting gap reverts
        // instead of wrapping totalMargin, which is the loss-socialization denominator.
        uint256 feeAmt = sr.feeFundFeeAmt;
        if (feeAmt == 0) return;
        s.solvencyState.totalMargin -= feeAmt.toUint128();
        // Together with MarginTransferred, the last totalMargin-bearing event of a transaction is
        // the final total.
        emit SwapFeesRemovedFromMargin(feeAmt, s.solvencyState.totalMargin);
    }

    function updateOpenInterest(PerpStorage storage s, int128 oldPerpDelta, int128 newPerpDelta) internal {
        OpenInterest memory openInterest = nextOpenInterest(s.oi, oldPerpDelta, newPerpDelta);

        checkUtilization(openInterest, s.cap);
        checkPhysicalCapacity(openInterest, s.physicalCap);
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

    function closeTaker(
        PerpStorage storage s,
        Position memory pos,
        address equityRecipient,
        uint256 posId,
        uint256 equity
    ) internal {
        transferMargin(s, -equity.toInt128(), equityRecipient);
        PerpFundingLogic.clearBase(s.fundingState, pos);
        delete s.positions[posId];
        delete s.takers[posId];
    }

    /// @dev Maker posVal is the range's inventory at mark; sold perps are already in it as USD, so they are never
    /// added again. The uncovered short only becomes the size once it exceeds that inventory (dust range).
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
            // Directional perp balance not covered by the remaining liquidity.
            residualPerps = delta.amount0() < 0 ? delta.amount0().abs().zeroFloorSub(perps) : delta.amount0().abs();
        }
        uint256 uncoveredVal = residualPerps.fullMulDiv(markP, Q96);
        if (delta.amount0() < 0) posVal = liquidityVal > uncoveredVal ? liquidityVal : uncoveredVal;
        else posVal = liquidityVal + uncoveredVal;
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
        int256 baseFunding = pos.fundingBaseX96.sFullMulDiv(cumls.fundingX96 - pos.lastCumlFundingX96, Q192, true);

        int256 perpAmtBelowX96 = maker.liquidity.toInt256()
            * (PerpFundingLogic.inverseSqrtPriceX96(sqrtPriceL) - PerpFundingLogic.inverseSqrtPriceX96(sqrtPriceU));
        int256 fundingBelow =
            perpAmtBelowX96.sFullMulDiv(makerFunding.belowX96 - maker.lastCumlFunding.belowX96, Q192, true);

        int256 fundingDivSqrtAmmPriceX192 =
            makerFunding.divSqrtPriceWithinX192 - maker.lastCumlFunding.divSqrtPriceWithinX192;
        int256 deltaCumlFundingWithinX96 = makerFunding.withinX96 - maker.lastCumlFunding.withinX96;
        int256 fundingDivSqrtUpperX192 =
            deltaCumlFundingWithinX96.sFullMulDiv(PerpFundingLogic.inverseSqrtPriceX96(sqrtPriceU), 1, false);
        int256 fundingWithin =
            maker.liquidity.toInt256().sFullMulDiv(fundingDivSqrtAmmPriceX192 - fundingDivSqrtUpperX192, Q192, true);
        int256 fundingCorrection = maker.liquidity.toInt256()
            .sFullMulDiv(cumls.fundingCorrectionX128 - maker.lastFundingCorrectionX128, Q128, true);

        unchecked {
            timeFees.funding = baseFunding + fundingBelow + fundingWithin + fundingCorrection;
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
        funding = pos.fundingBaseX96.sFullMulDiv(cumls.fundingX96 - pos.lastCumlFundingX96, Q192, true);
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
            s.ticks[tick].cumlFundingDivSqrtPOppX192 = s.cumls.fundingDivSqrtPX192;
            s.ticks[tick].lpFeeGrowthOutsideX128 = s.cumls.lpFeeGrowthGlobalX128;
        }

        emit TickInitialized(tick, s.ticks[tick].cumlFundingOppX96, s.ticks[tick].cumlFundingDivSqrtPOppX192);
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

        int256 cumlFundingDivSqrtPBelowLowerX192;
        int256 cumlFundingBelowUpperX96;
        int256 cumlFundingDivSqrtPBelowUpperX192;

        if (currentTick >= lowerTick) {
            makerFunding.belowX96 = tickLower.cumlFundingOppX96;
            cumlFundingDivSqrtPBelowLowerX192 = tickLower.cumlFundingDivSqrtPOppX192;
        } else {
            unchecked {
                makerFunding.belowX96 = cumls.fundingX96 - tickLower.cumlFundingOppX96;
                cumlFundingDivSqrtPBelowLowerX192 = cumls.fundingDivSqrtPX192 - tickLower.cumlFundingDivSqrtPOppX192;
            }
        }

        if (currentTick >= upperTick) {
            cumlFundingBelowUpperX96 = tickUpper.cumlFundingOppX96;
            cumlFundingDivSqrtPBelowUpperX192 = tickUpper.cumlFundingDivSqrtPOppX192;
        } else {
            unchecked {
                cumlFundingBelowUpperX96 = cumls.fundingX96 - tickUpper.cumlFundingOppX96;
                cumlFundingDivSqrtPBelowUpperX192 = cumls.fundingDivSqrtPX192 - tickUpper.cumlFundingDivSqrtPOppX192;
            }
        }

        unchecked {
            makerFunding.withinX96 = cumlFundingBelowUpperX96 - makerFunding.belowX96;
            makerFunding.divSqrtPriceWithinX192 = cumlFundingDivSqrtPBelowUpperX192 - cumlFundingDivSqrtPBelowLowerX192;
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

    /// @dev Applies a maker liquidity change to the physical ledger and enforces close coverage on the
    /// result. longX64/shortX64 are the calcCapacityX64 components at the current AMM price — for removals
    /// too, never a stored add-time value — and map crosswise: perp above the price (longX64) backs short
    /// closes, room below it (shortX64) backs long closes.
    ///
    /// Removals clamp at zero instead of using checked subtraction: pool-favoring sqrt-price rounding lets
    /// a live re-evaluation exceed the rotation-tracked ledger by sub-atom dust, and a strict subtraction
    /// would let that dust block final removals. Clamping under-reports, the conservative direction.
    function updatePhysicalCapacity(PerpStorage storage s, uint256 longX64, uint256 shortX64, bool add) internal {
        PhysicalCapacity memory phys = s.physicalCap;
        if (add) {
            phys.longCloseX64 += shortX64;
            phys.shortCloseX64 += longX64;
        } else {
            phys.longCloseX64 -= shortX64.min(phys.longCloseX64);
            phys.shortCloseX64 -= longX64.min(phys.shortCloseX64);
        }
        s.physicalCap = phys;

        checkPhysicalCapacity(s.oi, phys);
        emit PhysicalCapacityUpdated(phys);
    }

    /// @dev Each side's open interest must stay within the perp the pool can physically execute in its
    /// closing direction. Checked on both sides after every pool mutation and OI change, because an action
    /// on one side can consume the depth the other needs to close.
    function checkPhysicalCapacity(OpenInterest memory oi, PhysicalCapacity memory phys) internal pure {
        require(oi.long <= phys.longCloseX64 >> 64, LongCloseCapacityExceeded());
        require(oi.short <= phys.shortCloseX64 >> 64, ShortCloseCapacityExceeded());
    }

    function transferMargin(PerpStorage storage s, int128 marginDelta, address to) internal {
        if (marginDelta > 0) {
            checkTvlCap(s, marginDelta.abs());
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
        emit MarginTransferred(marginDelta, s.solvencyState.totalMargin);
    }

    /// @dev Enforces the market's hard cap on accounted TVL before a fresh USDC ingress. The Perp-side sum is
    /// totalMargin plus the three fee buckets; the controller adds USDC reserved for pending escrow claims, so
    /// Because fee reclassification and loss socialization only move value between these buckets, checking
    /// at ingress time is exact regardless of what else the transaction has already accrued. Escrowed claims
    /// are treated as already exited and do not count.
    function checkTvlCap(PerpStorage storage s, uint256 amount) internal view {
        FeeFund memory feeFund = s.feeFund;
        uint256 accountedTvl = uint256(s.solvencyState.totalMargin) + uint256(feeFund.insurance)
            + uint256(feeFund.creatorFees) + uint256(feeFund.protocolFees);
        if (accountedTvl + amount > s.tvlCap) revert TvlCapExceeded();
    }

    /// @dev Routes an external payout through the market's withdrawal controller when one is configured:
    /// instant payouts wire straight to the recipient after consuming bucket capacity, and payouts that do
    /// not fit are escrowed in full in the controller behind the market's challenge window. Escrowed funds
    /// have already left totalMargin, so the position action itself never reverts for capacity reasons.
    function releasePayout(address withdrawalController, address to, uint256 payout) internal {
        if (payout == 0) return;
        if (
            withdrawalController == address(0)
                || IWithdrawalController(withdrawalController).requestPayout(to, payout.toUint128())
        ) USDC.safeTransfer(to, payout);
        else USDC.safeTransfer(withdrawalController, payout);
    }
}
