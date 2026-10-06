// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerp} from "../interfaces/IPerp.sol";
import {Errors} from "./Errors.sol";
import {
    E6,
    INT_MIN_OPENING_MARGIN,
    MAX_TICK,
    MIN_OPENING_MARGIN,
    MIN_TICK,
    ONE_DAY,
    POOL_MANAGER,
    Q128,
    Q192,
    Q96,
    Q96_RES,
    USDC,
    WAD
} from "./Constants.sol";
import {
    AdjustMakerParams,
    AdjustTakerParams,
    Capacity,
    Cumulatives,
    FeeFund,
    FundingState,
    Maker,
    MakerFunding,
    MoveMakerParams,
    OpenInterest,
    OpenMakerParams,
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
import {IPricing} from "../interfaces/modules/IPricing.sol";
import {PerpAmmLogic} from "./PerpAmmLogic.sol";
import {PerpUtilizationLogic} from "./PerpUtilizationLogic.sol";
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
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";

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
/// the maker's position inventory or debt. Makers earn swap fees and utilization rewards through the same LP-fee
/// growth accumulator; utilization rewards reflect closing liquidity inside the cached strict price-impact band.
///
/// Maker funding is tracked with cumulative values at initialized ticks. As swaps cross ticks, PerpLogic updates tick
/// funding state so maker range exposure can be settled later. When a maker removes all liquidity, any remaining USD
/// balance is settled into margin. If residual perp exposure remains, the position record is kept and converts into a
/// taker position with taker margin ratios; otherwise the position closes and Perp clears its ownership record.
///
/// @dev TAKER POSITIONS
/// Takers use AMM swaps to buy or sell perp exposure. Positive perp delta is long exposure; negative perp delta is
/// short exposure. Taker open interest must remain within physical closing capacity. Economic capacity only sets fees.
/// Amount limits bound the USD paid on buys or received on sells, and maxTotalFee bounds swap fees.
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
/// payments reward eligible closing liquidity up to min(OI, economic capacity). The remainder accrues as a reserve
/// receivable, realized only when the taker settles: bad debt first, then insurance. Zero capacity uses the full
/// utilization bucket and directs all payments to reserve. Bands and allocations refresh prospectively after accrual.
/// Positions fund on their raw perp balance; maker range inventory is tracked exactly through swaps. The gap between
/// the two aggregates (V4 rounding dust) is lazily reconciled over active maker liquidity; settlement rounds toward
/// positive assessments, so quote-atom dust remains protocol-side.
///
/// @dev FEES AND SOLVENCY
/// Taker swaps pay fees on absolute USD volume. The backing pool is created with a zero LP fee, so no fee is charged
/// or donated through Uniswap: LP fees are taken in USDC out of taker margin and credited to in-range makers through
/// the market's own cumls.lpFeeGrowthGlobalX128 accumulator. Each filled swap segment quotes the fee module with
/// its active liquidity and the same pre-swap spot/EMA snapshot. Segment quote volumes replay V4's token1 rounding,
/// up for the input a buy pays and down for the output a sell receives, and sum to the swap's |amount1|. LP fees
/// round up and accrue to makers per segment; creator and insurance fee-rate products sum across segments and each
/// amount rounds up once per swap. Creator and protocol fees accrue in FeeFund, while insurance fees first repay
/// outstanding bad debt before rebuilding insurance. The protocol fee applies to total swap volume at the value
/// cached in PerpStorage, synced by Perp from ProtocolFeeManager.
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
/// Voluntary opens and adjustments pass one exposure-aware gate (_checkActionHealth) after all fees and funding are
/// settled, with pre- and post-action health measured at the same frozen snapshot mark so the comparison isolates
/// the requested action from price movement. An action is allowed when post-action health meets the live initial
/// margin ratio, or — as a repair — when it creates no new exposure, does not withdraw margin, and leaves health
/// no worse. New exposure means opening from zero, flipping taker side, growing the
/// absolute taker perp balance, or adding maker liquidity. The repair comparison uses ordinary settled equity,
/// preserves its sign, and compares exact cross-multiplied ratios rather than E6-rounded values. The initial-margin
/// branch instead uses cash-backed admission equity (admissionEquity): settled margin plus only the negative part of
/// the post-action unrealized PnL. Unrealized profit is never initial-margin collateral, whichever action created it
/// and however many calls ago, so a dislocated AMM cannot mint opening collateral and splitting an open across calls
/// cannot launder the first call's basis into the next; losses always count. The stored quote leg is one aggregate,
/// so a taker adjustment that mixes a loss with a favourable fill would let the fill's gain net that loss out of the
/// rule. adjustTaker and partial liquidation therefore move such a loss from the quote leg into margin before the
/// gate (_foldedQuote): a flip settles close-then-open on the same posId and folds the realized close PnL, a partial
/// reduce folds the loss its closed slice locks in, and an increase whose fill and existing leg disagree in sign folds
/// the losing side's mark PnL. Folds are equity-neutral and emit QuoteFolded. The increase fold is not reversed by a
/// later mark move, so it can keep admission stricter than a fresh position's until a full close resets the basis.
/// Voluntary maker-to-taker conversion applies the same admission equity against the taker initial ratio. Full
/// closes settle normally, outside the gate.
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
/// paid on a partial is min(nominal, max(post-slice equity − worst-case remainder close, 0)). That close is the
/// adverse edge of the price-impact band, and the fee rate is the module maximum plus `MAX_PROTOCOL_FEE`: a short
/// pays `δ + maxSwapFee × (1 + δ)` of remaining mark value, a long pays `δ + maxSwapFee × (1 − δ)`. A full close has
/// no remainder, so the reserve is zero and the cap is post-close equity. The paid fee cannot itself consume
/// insurance or mint bad debt. Partial `healthImproved` scores the equity-capped nominal fee, so a reserve that
/// zeros the payout cannot waive the freeze when post-slice equity still covers that fee. Negative equity scores
/// a zero fee, so an underwater partial that improves the loss ratio can still reduce exposure. Eligibility therefore lags a
/// fee-inclusive health measure by up to the swap-fee rate times position value, and the taker liquidation margin
/// ratio is the buffer that must absorb these closing costs: modules must set it comfortably above the total
/// swap-fee rate plus a slippage allowance, or boundary liquidations can realize bad debt.
///
/// A maker liquidation that leaves residual exposure converts the position into a taker whose forced close still
/// pays swap fees and slippage from margin. Every maker liquidation step, partial or full, therefore caps its fee at
/// the equity above the residual's taker liquidation buffer (live taker liquidation ratio times the residual a full
/// removal would leave at mark; a partial removal at the same price does not change that residual; a full liquidity
/// removal that converts to a taker keeps a non-zero buffer); inside that buffer the fee is zero, so neither a
/// conversion nor a chain of partials can consume it.
///
/// Partial taker liquidation compares pre and post-health using the same snap.markPrice. The liquidation swap may
/// refresh AMM rate but does not evaluate the remaining exposure using the latest price.
///
/// Risk checks enforce physical close-capacity and price-impact bounds. Trades or liquidity removals revert if they
/// would leave taker open interest above physical closing capacity. Swaps revert if the post-swap AMM price is outside
/// the sqrt-price bounds returned by the PriceImpact module, relaxed on whichever side
/// excludes the pre-swap price so that an AMM stranded outside the band can still converge on the mark (see
/// IPriceImpact).
///
/// @dev PHYSICAL CLOSE CAPACITY
/// An X64 ledger tracks the perp the pool can execute in each closing direction, independently of fee eligibility.
/// Maker changes credit or debit their contribution at the current AMM price, and every taker swap rotates its filled
/// amount between the two directions. After every pool mutation and OI change, both sides of open interest must stay
/// within the ledger (_checkPhysicalCapacity) or the action reverts. Closes pass on their own side because rotation
/// credits exactly what they consume in OI.
///
/// That guarantee covers the checks, not the fill: V4 rounds each swap segment in the pool's favour, so
/// executable short-close (buy) depth can sit a few atoms below shortCloseX64 (a gap that grows with swap count),
/// while the long-close (sell) side is only ever understated. A full short close at exact
/// oi.short == floor(shortCloseX64) can then fail its all-or-nothing fill; closing a few atoms less, or adding
/// a sliver of above-price liquidity, restores it. A full short liquidation instead writes the unfilled atoms off
/// at mark, as long as the ledger still covers the pool's real inventory (fundingState.inventoryX96).
///
/// @dev TRUST ASSUMPTIONS
/// Modules are trusted market configuration. A malicious or misconfigured module can affect mark price, funding,
/// utilization fees, swap fees, margin requirements, liquidation eligibility, and whether trades are accepted.

library PerpLogic {
    using FixedPointMathLib for *;
    using SignedFixedPointMathLib for *;
    using SafeCastLib for *;
    using SafeTransferLib for address;

    /*//////////////////////////////////////////////////////////////////////////
                                   MAKER ACTIONS
    //////////////////////////////////////////////////////////////////////////*/

    function openMaker(PerpStorage storage s, PoolId poolId, OpenMakerParams calldata p)
        external
        returns (uint256 posId)
    {
        require(p.margin >= MIN_OPENING_MARGIN, Errors.MarginTooLow());
        require(p.tickLower >= MIN_TICK && p.tickUpper <= MAX_TICK, Errors.TicksOutOfBounds());
        require(p.liquidity != 0, Errors.ZeroLiquidity());
        posId = s.nextPosId++;

        Snapshot memory snap = accrue(s, poolId);

        if (!isTickInitialized(poolId, p.tickLower)) initTick(s, p.tickLower, snap.tick);
        if (!isTickInitialized(poolId, p.tickUpper)) initTick(s, p.tickUpper, snap.tick);

        Delta delta = PerpAmmLogic.modifyLiquidity(posId, p.tickLower, p.tickUpper, p.liquidity.toInt128());
        checkMakerAmountLimits(p.liquidity.toInt128(), delta, p.maxAmt0In, p.maxAmt1In);

        uint160 sqrtPl = TickMath.getSqrtPriceAtTick(p.tickLower);
        uint160 sqrtPu = TickMath.getSqrtPriceAtTick(p.tickUpper);

        (uint256 longX64, uint256 shortX64) = calcCapacityX64(snap.sqrtAmmPrice, sqrtPl, sqrtPu, p.liquidity);
        Capacity memory cap = Capacity({long: (longX64 >> 64).toUint128(), short: (shortX64 >> 64).toUint128()});
        checkCapacityIncrement(cap);
        updatePhysicalCapacity(s, longX64, shortX64, true);

        s.positions[posId] = Position({delta: delta, margin: p.margin, lastCumlFundingX96: s.cumls.fundingX96});
        PerpFundingLogic.changeLiquidity(
            s.fundingState, snap.sqrtAmmPrice, sqrtPl, sqrtPu, p.liquidity.toInt128(), delta.amount0()
        );

        s.makers[posId] = Maker({
            tickLower: p.tickLower,
            tickUpper: p.tickUpper,
            liquidity: p.liquidity,
            lastLpFeeGrowthInsideX128: lpFeeGrowthInside(s, p.tickLower, p.tickUpper, snap.tick),
            lastCumlFunding: makerCumlFunding(s, p.tickLower, p.tickUpper, snap.tick, sqrtPu),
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

        refreshRatesAndEmas(s, poolId, snap.spots, snap.emas, snap.markPrice, true);
        transferMargin(s, p.margin.toInt128(), address(this));
        emit IPerp.MakerOpened(
            posId,
            p.holder,
            p.margin,
            p.tickLower,
            p.tickUpper,
            p.liquidity,
            snap.markPrice,
            delta,
            s.positions[posId].lastCumlFundingX96,
            s.makers[posId].lastCumlFunding
        );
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

        Delta delta = PerpAmmLogic.modifyLiquidity(p.posId, maker.tickLower, maker.tickUpper, p.liquidityDelta);
        checkMakerAmountLimits(p.liquidityDelta, delta, p.amt0Limit, p.amt1Limit);

        uint160 sqrtPl = TickMath.getSqrtPriceAtTick(maker.tickLower);
        uint160 sqrtPu = TickMath.getSqrtPriceAtTick(maker.tickUpper);

        MakerFunding memory makerFunding = makerCumlFunding(s, maker.tickLower, maker.tickUpper, snap.tick, sqrtPu);
        int256 funding = makerFundingAccrued(s, pos, maker, makerFunding, sqrtPl, sqrtPu);

        int256 preSettledMargin = pos.margin.toInt256() + lpFees.toInt256() - funding;
        Delta oldDelta = pos.delta;

        pos.margin = (preSettledMargin + p.marginDelta).toUint256().toUint128();
        pos.delta = oldDelta + delta;
        pos.lastCumlFundingX96 = s.cumls.fundingX96;

        maker.liquidity = (oldLiquidity.toInt128() + p.liquidityDelta).toUint256().toUint128();
        maker.lastCumlFunding = makerFunding;
        maker.lastFundingCorrectionX128 = s.cumls.fundingCorrectionX128;
        maker.lastLpFeeGrowthInsideX128 = lpFeeGrowthInsideX128;

        PerpFundingLogic.changeLiquidity(
            s.fundingState, snap.sqrtAmmPrice, sqrtPl, sqrtPu, p.liquidityDelta, delta.amount0()
        );

        if (p.liquidityDelta > 0) {
            (uint256 longX64, uint256 shortX64) =
                calcCapacityX64(snap.sqrtAmmPrice, sqrtPl, sqrtPu, p.liquidityDelta.abs().toUint128());
            checkCapacityIncrement(Capacity({long: (longX64 >> 64).toUint128(), short: (shortX64 >> 64).toUint128()}));
            updatePhysicalCapacity(s, longX64, shortX64, true);
        } else if (p.liquidityDelta < 0) {
            uint128 removedLiquidity = p.liquidityDelta.abs().toUint128();
            (uint256 longX64, uint256 shortX64) = calcCapacityX64(snap.sqrtAmmPrice, sqrtPl, sqrtPu, removedLiquidity);
            updatePhysicalCapacity(s, longX64, shortX64, false);
        }

        require(p.marginDelta >= 0 || pos.margin.toInt256() >= INT_MIN_OPENING_MARGIN, Errors.MarginTooLow());
        transferMargin(s, p.marginDelta, msg.sender);

        if (maker.liquidity != 0) {
            (uint256 preVal, int256 prePnl) =
                valPnl(oldDelta, snap.sqrtAmmPrice, sqrtPl, sqrtPu, oldLiquidity, snap.markPrice);
            (uint256 val, int256 pnl) =
                valPnl(pos.delta, snap.sqrtAmmPrice, sqrtPl, sqrtPu, maker.liquidity, snap.markPrice);
            (uint24 initMr,,) = s.modules.marginRatios.makerMarginRatios();
            // A withdrawal is never a repair, and neither is adding liquidity. Both must meet the live
            // initial ratio. A liquidity reduction or a deposit with no withdrawal may repair.
            bool repairEligible = p.marginDelta >= 0 && p.liquidityDelta <= 0;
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
            refreshRatesAndEmas(s, poolId, snap.spots, snap.emas, snap.markPrice, p.liquidityDelta != 0);
            emit IPerp.MakerAdjusted(
                p.posId,
                owner,
                p.marginDelta,
                p.liquidityDelta,
                funding,
                lpFees,
                pos.delta,
                pos.margin,
                maker.liquidity,
                pos.lastCumlFundingX96,
                maker.lastCumlFunding
            );
        } else {
            deleteTicks(s, poolId, maker.tickLower, maker.tickUpper);

            if (pos.delta.amount0() != 0) {
                // Conversions re-enter the taker book, so settled margin must meet the same opening
                // floor as openTaker; otherwise fee-eroded makers could mint sub-floor taker dust
                // that consumes OI capacity but is uneconomic to liquidate or backstop. The maker
                // can top up past the floor with a positive marginDelta in this same call.
                require(pos.margin >= MIN_OPENING_MARGIN, Errors.MarginTooLow());
                // The quote leg stays in the taker delta (as for any taker) so the health gate
                // values the full residual position; folding it into margin demanded quote
                // prepayment even when the perp leg left the position solvent. A conversion admits
                // a new taker position, so it is held to the same cash-backed admission equity as
                // a taker open: the residual inventory's unrealized profit cannot be its collateral.
                (uint256 val, int256 pnl) = valPnl(pos.delta, snap.markPrice);
                int256 takerAdmissionEquity = admissionEquity(pos.margin.toInt256(), pnl);
                (uint24 takerInitMr,,) = s.modules.marginRatios.takerMarginRatios();
                require(isHealthy(takerAdmissionEquity, val, takerInitMr), Errors.MarginRatioTooLow());

                s.positions[p.posId] = pos;
                s.takers[p.posId] = currentTaker(s, pos.delta.amount0());
                updateOpenInterest(s, 0, pos.delta.amount0());
                refreshRatesAndEmas(s, poolId, snap.spots, snap.emas, snap.markPrice, p.liquidityDelta != 0);
                emit IPerp.OpenInterestUpdated(s.oi);
                emit IPerp.MakerConverted(
                    p.posId,
                    owner,
                    p.marginDelta,
                    p.liquidityDelta,
                    funding,
                    lpFees,
                    pos.delta,
                    pos.margin,
                    0,
                    pos.lastCumlFundingX96,
                    MakerFunding(0, 0)
                );
            } else {
                int256 equity = pos.margin.toInt256() + pos.delta.amount1();
                require(equity >= 0, Errors.NegativeMargin());
                transferMargin(s, -equity.toInt128(), msg.sender);
                burn = true;
                refreshRatesAndEmas(s, poolId, snap.spots, snap.emas, snap.markPrice, p.liquidityDelta != 0);
                emit IPerp.MakerClosed(
                    p.posId,
                    owner,
                    p.marginDelta,
                    p.liquidityDelta,
                    funding,
                    lpFees,
                    pos.delta,
                    0,
                    0,
                    0,
                    MakerFunding(0, 0)
                );
                delete s.positions[p.posId];
            }

            delete s.makers[p.posId];
        }
    }

    /*//////////////////////////////////////////////////////////////////////////
                                   TAKER ACTIONS
    //////////////////////////////////////////////////////////////////////////*/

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
        emit IPerp.TakerOpened(posId, p.holder, netMargin.toUint256().toUint128(), sr, pos.lastCumlFundingX96);
    }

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

    function closeTaker(PerpStorage storage s, address equityRecipient, uint256 posId, uint256 equity) internal {
        transferMargin(s, -equity.toInt128(), equityRecipient);
        delete s.positions[posId];
        delete s.takers[posId];
    }

    /*//////////////////////////////////////////////////////////////////////////
                               PERMISSIONLESS ACTIONS
    //////////////////////////////////////////////////////////////////////////*/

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

    function touch(PerpStorage storage s, PoolId poolId) external {
        Snapshot memory snap = accrue(s, poolId);
        refreshRatesAndEmas(s, poolId, snap.spots, snap.emas);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                      ACCRUAL
    //////////////////////////////////////////////////////////////////////////*/

    function accrue(PerpStorage storage s, PoolId poolId) public returns (Snapshot memory snap) {
        return accrue(s, poolId, SafeBeaconIndex.read(s.modules.beacon, s.latency));
    }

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
    function previewAccrue(PerpStorage storage s, PoolId poolId)
        internal
        view
        returns (Snapshot memory snap, Cumulatives memory cumls)
    {
        (snap, cumls) = _previewAccrue(s, poolId, SafeBeaconIndex.read(s.modules.beacon, s.latency));
    }

    /// @dev Conservative refresh for callers that do not supply an unchanged-pool guarantee.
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
        emit IPerp.RatesAndEmasRefreshed(newRates, newSpots, s.emas);
        // Capacity storage is written inside PerpUtilizationLogic.refresh; emit after rates so log order
        // matches Cumulatives → Rates → Capacity → position.
        emit IPerp.CapacityUpdated(s.cap);
    }

    function _utilization(uint128 oi, uint128 capacity) private pure returns (uint256) {
        return capacity == 0 ? E6 : uint256(oi).fullMulDiv(E6, capacity).min(E6);
    }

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

    function _markPrice(IPricing pricing, PricePair memory spots, PricePair memory emas)
        private
        view
        returns (uint256)
    {
        return pricing.fairPrice(spots.ammPrice, spots.index, emas.ammPrice, emas.index);
    }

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
    function capLiqFee(uint256 nominalReward, int256 equityBeforeReward) internal pure returns (uint256 paid) {
        if (equityBeforeReward <= 0) return 0;

        uint256 availableEquity = equityBeforeReward.toUint256();
        return nominalReward < availableEquity ? nominalReward : availableEquity;
    }

    /// @dev Nominal maker liquidation fee base for removing `liquidityAmount`: the maker value removed, excluding PnL
    /// lost solely because V4 floors each principal withdrawal. Inventory is taken at the mark clamped into the range,
    /// not at the live pool price. Settlement still uses real modifyLiquidity amounts; only the fee uses this
    /// hypothetical so a same-block pool push cannot inflate the reward.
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
    function admissionEquity(int256 settledMargin, int256 pnl) internal pure returns (int256) {
        return pnl < 0 ? settledMargin + pnl : settledMargin;
    }

    function isHealthy(int256 equity, uint256 posVal, uint24 refMr) internal pure returns (bool) {
        return (equity <= 0 ? 0 : equity.toUint256().fullMulDiv(E6, posVal == 0 ? 1 : posVal)) >= refMr;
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
        require(
            isHealthy(admissionEquity(postMargin, postPnl), postVal, initMr)
                || (repairEligible && _healthNotWorse(preEquity, preVal, postMargin + postPnl, postVal)),
            Errors.MarginRatioTooLow()
        );
    }

    function checkMakerAmountLimits(int128 liqDelta, Delta delta, uint256 amt0Limit, uint256 amt1Limit) internal pure {
        if (liqDelta > 0) {
            require(delta.amount1().abs() <= amt1Limit && delta.amount0().abs() <= amt0Limit, Errors.MaxAmtExceeded());
        } else if (liqDelta < 0) {
            require(delta.amount1().abs() >= amt1Limit && delta.amount0().abs() >= amt0Limit, Errors.MinAmtUnmet());
        }
    }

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
    function _createsNewExposure(int256 oldPerpBalance, int256 newPerpBalance) private pure returns (bool) {
        if (newPerpBalance == 0) return false;
        if (oldPerpBalance == 0 || (oldPerpBalance < 0) != (newPerpBalance < 0)) return true;
        return newPerpBalance.abs() > oldPerpBalance.abs();
    }

    /// @dev Quote moved from a taker's delta into its margin so admission cannot net a loss against a favourable fill
    /// versus the mark. Equity, liquidation, and close payouts are unchanged; only the margin / quote split moves.
    /// - Flip: the closed position's quote plus its close hop, the realized close PnL, gain or loss. Only the open
    ///   hop's quote stays in the delta, so a flip needs what close-then-open needs.
    /// - Partial reduce: the loss the closed slice locks in below its average cost (lockedInLoss).
    /// - Increase: when the existing leg and the fill disagree in sign at the mark, the losing side's PnL: the
    ///   existing loss when the fill beats the mark, the fill's mark loss when the existing leg is in profit. This
    ///   resets that side's basis to the mark, and a later mark move does not reverse it, so admission can stay
    ///   stricter than a fresh position's until a full close. It is never looser, and reductions and deposits still
    ///   pass through the repair branch on real equity.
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
    /// where the kept slice's paper gain can net it. A loss hidden that way needs the entry between the pool and the
    /// mark, so per unit it is below the pool-to-mark gap, and a pool stranded outside the price-impact band cannot be
    /// reduced away from the mark. With the band below the taker liquidation ratio, as deployed, the cap therefore
    /// binds only on a position that is already liquidatable.
    function lockedInLoss(Delta oldDelta, Delta netDelta, int256 margin) internal pure returns (int256 loss) {
        int256 keptQuote =
            int256(oldDelta.amount1()).sFullMulDiv(netDelta.amount0().abs().toInt256(), oldDelta.amount0().abs(), true);
        loss = netDelta.amount1() - keptQuote;
        if (loss >= 0 || margin <= 0) return 0;
        if (loss < -margin) loss = -margin;
    }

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
    /// fullMulDiv's 512-bit intermediate: flooring the quotient is harmless against an integer threshold
    /// (floor(a * b / d) >= c if a * b >= c * d), so E6 rounding cannot mask a health decrease, and non-positive
    /// equity keeps its ordering instead of being floored to zero. A zero value falls back to 1 — the same
    /// convention as isHealthy and healthImproved, defining a valueless position's health as its bare equity — so a
    /// zero denominator cannot vacuously satisfy the comparison. fullMulDiv reverts if the quotient itself exceeds
    /// uint256, which requires magnitudes far beyond any real market; that failure is a revert, never a wrong
    /// comparison.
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

    /// @dev Full-range token0 amounts at X64 precision: above-price first, below-price second.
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

    /// @dev Preserve the minimum whole-perp contribution required for liquidity additions.
    function checkCapacityIncrement(Capacity memory cap) internal pure {
        require(cap.long != 0 || cap.short != 0, Errors.ZeroCapacity());
    }

    /*//////////////////////////////////////////////////////////////////////////
                             OPEN INTEREST AND SOLVENCY
    //////////////////////////////////////////////////////////////////////////*/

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
        // A swap can move the amm price, which a pricing module may fold into the mark. A zero swap leaves
        // the snapshot mark valid.
        if (poolMutated) refreshRatesAndEmas(s, poolId, newSpots, snap.emas);
        else refreshRatesAndEmas(s, poolId, newSpots, snap.emas, snap.markPrice, false);
        emit IPerp.OpenInterestUpdated(s.oi);
    }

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
    function removeReserveFromMargin(PerpStorage storage s, uint256 insuranceCredit) internal {
        if (insuranceCredit == 0) return;
        s.solvencyState.totalMargin -= insuranceCredit.toUint128();
        emit IPerp.UtilizationReserveRemovedFromMargin(insuranceCredit, s.solvencyState.totalMargin);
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
        emit IPerp.SwapFeesRemovedFromMargin(feeAmt, s.solvencyState.totalMargin);
    }

    function updateOpenInterest(PerpStorage storage s, int128 oldPerpDelta, int128 newPerpDelta) internal {
        OpenInterest memory openInterest = _nextOpenInterest(s.oi, oldPerpDelta, newPerpDelta);

        checkPhysicalCapacity(openInterest, s.physicalCap);
        s.oi = openInterest;
    }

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

    function makerLpFeesAccrued(Maker memory maker, uint256 lpFeeGrowthInsideX128) internal pure returns (uint256) {
        // LP fee growth wraps by design, as in Uniswap; only deltas are meaningful.
        unchecked {
            return (lpFeeGrowthInsideX128 - maker.lastLpFeeGrowthInsideX128).fullMulDiv(maker.liquidity, Q128);
        }
    }

    function takerFeesAccrued(PerpStorage storage s, Taker memory taker, Position memory pos)
        internal
        view
        returns (int256 total, int256 funding, uint256 util)
    {
        return takerFeesAccrued(s.cumls, taker, pos);
    }

    /// @dev Memory-cumulatives variant shared with previewPosition (see makerFundingAccrued).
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

    /// @dev Maker posVal is the larger of the range's inventory and its perp debt, both at mark. Sold perps sit in the
    /// inventory as USD and are never added on top. The debt is the short left once the range has sold all its perps,
    /// so no pool move raises it and an add raises it by the perps deposited. A long residual adds to the inventory.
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

    function valPnl(Delta delta, uint256 markP) internal pure returns (uint256 posVal, int256 unrealizedPnl) {
        int256 perpVal = delta.amount0().sFullMulDiv(markP.toInt256(), Q96, false);
        posVal = perpVal.abs();
        unrealizedPnl = perpVal + delta.amount1();
    }

    /*//////////////////////////////////////////////////////////////////////////
                                       TICKS
    //////////////////////////////////////////////////////////////////////////*/

    function deleteTicks(PerpStorage storage s, PoolId poolId, int24 tickA, int24 tickB) internal {
        if (!isTickInitialized(poolId, tickA)) {
            delete s.ticks[tickA];
            emit IPerp.TickDeleted(tickA);
        }

        if (!isTickInitialized(poolId, tickB)) {
            delete s.ticks[tickB];
            emit IPerp.TickDeleted(tickB);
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

    function initTick(PerpStorage storage s, int24 tick, int24 currentTick) internal {
        if (tick <= currentTick) {
            s.ticks[tick].cumlFundingOppX96 = s.cumls.fundingX96;
            s.ticks[tick].cumlFundingDivSqrtPOppX192 = s.cumls.fundingDivSqrtPX192;
            s.ticks[tick].lpFeeGrowthOutsideX128 = s.cumls.lpFeeGrowthGlobalX128;
        }

        emit IPerp.TickInitialized(tick, s.ticks[tick].cumlFundingOppX96, s.ticks[tick].cumlFundingDivSqrtPOppX192);
    }

    function isTickInitialized(PoolId poolId, int24 tick) internal view returns (bool) {
        (uint128 tickLowerLiquidityGrossBefore,) = StateLibrary.getTickLiquidity(POOL_MANAGER, poolId, tick);
        return tickLowerLiquidityGrossBefore > 0;
    }

    /*//////////////////////////////////////////////////////////////////////////
                                      FUNDING
    //////////////////////////////////////////////////////////////////////////*/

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
    /// unaffected by lazy accrual, so they are always read from storage. sqrtPriceU is the range's upper sqrt price.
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

    /// @dev Applies a maker liquidity change to the physical ledger and enforces close coverage on the
    /// result. longX64/shortX64 are the calcCapacityX64 components at the current AMM price — for removals
    /// too, never a stored add-time value — and map crosswise: perp above the price (longX64) backs short
    /// closes, room below it (shortX64) backs long closes.
    ///
    /// Removals clamp at zero instead of using checked subtraction: pool-favoring sqrt-price rounding lets
    /// a live re-evaluation exceed the rotation-tracked ledger by sub-atom dust, and a strict subtraction
    /// would let that dust block final removals. Clamping under-reports, the conservative direction.
    /// With no maker liquidity left, both directions are zero regardless of any positive rotation residue.
    /// This also prevents a subsequent maker conversion from admitting unbacked taker open interest.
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

    /// @dev Each side's open interest must stay within the perp the pool can physically execute in its
    /// closing direction. Checked on both sides after every pool mutation and OI change, because an action
    /// on one side can consume the depth the other needs to close.
    function checkPhysicalCapacity(OpenInterest memory oi, PhysicalCapacity memory phys) internal pure {
        require(oi.long <= phys.longCloseX64 >> 64, Errors.LongCloseCapacityExceeded());
        require(oi.short <= phys.shortCloseX64 >> 64, Errors.ShortCloseCapacityExceeded());
    }

    /*//////////////////////////////////////////////////////////////////////////
                                 MARGIN AND PAYOUTS
    //////////////////////////////////////////////////////////////////////////*/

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

    /// @dev Transfers unaccounted USDC directly without changing the books.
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

    /// @dev Enforces the market's hard cap on accounted TVL before a fresh USDC ingress. The Perp-side sum is
    /// totalMargin plus the three fee buckets; the controller adds USDC reserved for pending escrow claims, so
    /// Because fee reclassification and loss socialization only move value between these buckets, checking
    /// at ingress time is exact regardless of what else the transaction has already accrued. Escrowed claims
    /// are treated as already exited and do not count.
    function _checkTvlCap(PerpStorage storage s, uint256 amount) private view {
        FeeFund memory feeFund = s.feeFund;
        uint256 accountedTvl = uint256(s.solvencyState.totalMargin) + uint256(feeFund.insurance)
            + uint256(feeFund.creatorFees) + uint256(feeFund.protocolFees);
        require(accountedTvl + amount <= s.tvlCap, Errors.TvlCapExceeded());
    }
}
