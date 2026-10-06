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
import {PerpTickLogic} from "./PerpTickLogic.sol";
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

        if (!_isTickInitialized(poolId, p.tickLower)) _initTick(s, p.tickLower, snap.tick);
        if (!_isTickInitialized(poolId, p.tickUpper)) _initTick(s, p.tickUpper, snap.tick);

        Delta delta = PerpAmmLogic.modifyLiquidity(posId, p.tickLower, p.tickUpper, p.liquidity.toInt128());
        _checkMakerAmountLimits(p.liquidity.toInt128(), delta, p.maxAmt0In, p.maxAmt1In);

        uint160 sqrtPl = TickMath.getSqrtPriceAtTick(p.tickLower);
        uint160 sqrtPu = TickMath.getSqrtPriceAtTick(p.tickUpper);

        (uint256 longX64, uint256 shortX64) = calcCapacityX64(snap.sqrtAmmPrice, sqrtPl, sqrtPu, p.liquidity);
        Capacity memory cap = Capacity({long: (longX64 >> 64).toUint128(), short: (shortX64 >> 64).toUint128()});
        _checkCapacityIncrement(cap);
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
            lastCumlFunding: makerCumlFunding(s, p.tickLower, p.tickUpper, snap.tick),
            lastFundingCorrectionX128: s.cumls.fundingCorrectionX128
        });

        (uint256 val, int256 pnl) = valPnl(delta, snap.sqrtAmmPrice, sqrtPl, sqrtPu, p.liquidity, snap.markPrice);
        (uint24 initMr,,) = s.modules.marginRatios.makerMarginRatios();
        // There is no prior position to repair, so only the admission branch applies.
        _checkActionHealth({
            initMr: initMr,
            repairEligible: false,
            preEquity: 0,
            preVal: 0,
            postMargin: p.margin.toInt256(),
            postPnl: pnl,
            postVal: val
        });

        refreshRatesAndEmas(s, poolId, snap.spots, snap.emas);
        transferMargin(s, p.margin.toInt128(), address(this));
        emit IPerp.MakerOpened(posId, p.holder);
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
        _checkMakerAmountLimits(p.liquidityDelta, delta, p.amt0Limit, p.amt1Limit);

        uint160 sqrtPl = TickMath.getSqrtPriceAtTick(maker.tickLower);
        uint160 sqrtPu = TickMath.getSqrtPriceAtTick(maker.tickUpper);

        MakerFunding memory makerFunding = makerCumlFunding(s, maker.tickLower, maker.tickUpper, snap.tick);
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
            _checkCapacityIncrement(Capacity({long: (longX64 >> 64).toUint128(), short: (shortX64 >> 64).toUint128()}));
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
            _checkActionHealth({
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
            emit IPerp.MakerAdjusted(p.posId, owner, p.marginDelta, p.liquidityDelta, funding, 0, 0, lpFees);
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

                Taker memory taker = currentTaker(s);

                s.positions[p.posId] = pos;
                s.takers[p.posId] = taker;
                updateOpenInterest(s, 0, pos.delta.amount0());
                emit IPerp.MakerConverted(p.posId, owner, p.marginDelta, p.liquidityDelta, funding, 0, 0, lpFees);
            } else {
                int256 equity = pos.margin.toInt256() + pos.delta.amount1();
                require(equity >= 0, Errors.NegativeMargin());
                transferMargin(s, -equity.toInt128(), msg.sender);
                burn = true;
                emit IPerp.MakerClosed(p.posId, owner, p.marginDelta, p.liquidityDelta, funding, 0, 0, lpFees);
                delete s.positions[p.posId];
            }

            delete s.makers[p.posId];
        }

        refreshRatesAndEmas(s, poolId, snap.spots, snap.emas);
    }

    /// @dev Rewrites `posId`'s maker ticks and liquidity without minting a new id. Final liquidity must be
    /// nonzero; convert/close is not taken mid-move. Physical capacity is checked on the net remove+add.
    function moveMaker(PerpStorage storage s, PoolId poolId, MoveMakerParams calldata p, address owner) external {
        require(p.liquidity != 0, Errors.ZeroLiquidity());
        require(p.tickLower >= MIN_TICK && p.tickUpper <= MAX_TICK, Errors.TicksOutOfBounds());

        Position memory pos = s.positions[p.posId];
        Maker memory maker = s.makers[p.posId];
        require(p.tickLower != maker.tickLower || p.tickUpper != maker.tickUpper, Errors.IdenticalTicks());

        (uint24 initMr,,) = s.modules.marginRatios.makerMarginRatios();
        Snapshot memory snap = accrue(s, poolId);

        uint128 oldLiquidity = maker.liquidity;
        int24 oldLower = maker.tickLower;
        int24 oldUpper = maker.tickUpper;
        uint160 oldSqrtPl = TickMath.getSqrtPriceAtTick(oldLower);
        uint160 oldSqrtPu = TickMath.getSqrtPriceAtTick(oldUpper);

        // Settle LP fees and maker funding against the OLD range only. Do not credit the checkpoint jump
        // onto the new range as earned fees.
        uint256 oldLpFeeGrowthInsideX128 = lpFeeGrowthInside(s, oldLower, oldUpper, snap.tick);
        uint256 lpFees = makerLpFeesAccrued(maker, oldLpFeeGrowthInsideX128);
        MakerFunding memory oldMakerFunding = makerCumlFunding(s, oldLower, oldUpper, snap.tick);
        int256 funding = makerFundingAccrued(s, pos, maker, oldMakerFunding, oldSqrtPl, oldSqrtPu);

        int256 preSettledMargin = pos.margin.toInt256() + lpFees.toInt256() - funding;
        Delta oldDelta = pos.delta;

        pos.margin = (preSettledMargin + p.marginDelta).toUint256().toUint128();
        require(p.marginDelta >= 0 || pos.margin.toInt256() >= INT_MIN_OPENING_MARGIN, Errors.MarginTooLow());
        transferMargin(s, p.marginDelta, msg.sender);

        // Remove the old range, then book its raw pool delta and exact funding geometry. Never convert mid-move.
        Delta removeDelta = PerpAmmLogic.modifyLiquidity(p.posId, oldLower, oldUpper, -oldLiquidity.toInt128());
        PerpFundingLogic.changeLiquidity(
            s.fundingState, snap.sqrtAmmPrice, oldSqrtPl, oldSqrtPu, -oldLiquidity.toInt128(), removeDelta.amount0()
        );
        bool removedLastMaker = s.fundingState.makerLiquidity == 0;
        _checkMakerAmountLimits(-oldLiquidity.toInt128(), removeDelta, p.removeAmt0Min, p.removeAmt1Min);
        deleteTicks(s, poolId, oldLower, oldUpper);

        uint160 newSqrtPl = TickMath.getSqrtPriceAtTick(p.tickLower);
        uint160 newSqrtPu = TickMath.getSqrtPriceAtTick(p.tickUpper);
        if (!_isTickInitialized(poolId, p.tickLower)) _initTick(s, p.tickLower, snap.tick);
        if (!_isTickInitialized(poolId, p.tickUpper)) _initTick(s, p.tickUpper, snap.tick);

        Delta addDelta = PerpAmmLogic.modifyLiquidity(p.posId, p.tickLower, p.tickUpper, p.liquidity.toInt128());
        _checkMakerAmountLimits(p.liquidity.toInt128(), addDelta, p.addAmt0Max, p.addAmt1Max);

        PerpFundingLogic.changeLiquidity(
            s.fundingState, snap.sqrtAmmPrice, newSqrtPl, newSqrtPu, p.liquidity.toInt128(), addDelta.amount0()
        );

        (uint256 removeLongX64, uint256 removeShortX64) =
            calcCapacityX64(snap.sqrtAmmPrice, oldSqrtPl, oldSqrtPu, oldLiquidity);
        (uint256 addLongX64, uint256 addShortX64) =
            calcCapacityX64(snap.sqrtAmmPrice, newSqrtPl, newSqrtPu, p.liquidity);
        _checkCapacityIncrement(
            Capacity({long: (addLongX64 >> 64).toUint128(), short: (addShortX64 >> 64).toUint128()})
        );
        updatePhysicalCapacityNet(s, removeLongX64, removeShortX64, addLongX64, addShortX64, removedLastMaker);

        // Checkpoints are for the NEW range only — attaching old-range growth would mint unbacked margin.
        maker.tickLower = p.tickLower;
        maker.tickUpper = p.tickUpper;
        maker.liquidity = p.liquidity;
        maker.lastLpFeeGrowthInsideX128 = lpFeeGrowthInside(s, p.tickLower, p.tickUpper, snap.tick);
        maker.lastCumlFunding = makerCumlFunding(s, p.tickLower, p.tickUpper, snap.tick);
        maker.lastFundingCorrectionX128 = s.cumls.fundingCorrectionX128;

        pos.delta = oldDelta + removeDelta + addDelta;
        pos.lastCumlFundingX96 = s.cumls.fundingX96;

        (uint256 val, int256 pnl) =
            valPnl(pos.delta, snap.sqrtAmmPrice, newSqrtPl, newSqrtPu, maker.liquidity, snap.markPrice);
        // Tick change is new maker exposure: same admission gate as openMaker.
        _checkActionHealth({
            initMr: initMr,
            repairEligible: false,
            preEquity: 0,
            preVal: 0,
            postMargin: pos.margin.toInt256(),
            postPnl: pnl,
            postVal: val
        });

        s.positions[p.posId] = pos;
        s.makers[p.posId] = maker;

        refreshRatesAndEmas(s, poolId, snap.spots, snap.emas);
        emit IPerp.MakerMoved(
            p.posId,
            owner,
            oldLower,
            oldUpper,
            p.tickLower,
            p.tickUpper,
            oldLiquidity,
            p.liquidity,
            p.marginDelta,
            funding,
            lpFees
        );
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

        applyTakerSwapState(s, poolId, snap, 0, sr.delta.amount0(), sr);

        int256 netMargin = p.margin.toInt256() - sr.totalFeeAmt;
        require(netMargin >= INT_MIN_OPENING_MARGIN, Errors.MarginTooLow());

        Position memory pos = Position({
            delta: sr.delta, margin: netMargin.toUint256().toUint128(), lastCumlFundingX96: s.cumls.fundingX96
        });
        PerpFundingLogic.changeBase(s.fundingState, sr.delta.amount0());
        s.positions[posId] = pos;
        s.takers[posId] = currentTaker(s);

        (uint256 val, int256 pnl) = valPnl(sr.delta, snap.markPrice);
        (uint24 initMr,,) = s.modules.marginRatios.takerMarginRatios();
        // There is no prior position to repair, so only the admission branch applies.
        _checkActionHealth({
            initMr: initMr,
            repairEligible: false,
            preEquity: 0,
            preVal: 0,
            postMargin: netMargin,
            postPnl: pnl,
            postVal: val
        });

        removeSwapFeesFromMargin(s, sr);
        emit IPerp.TakerOpened(posId, p.holder, p.margin, sr);
    }

    function adjustTaker(PerpStorage storage s, PoolId poolId, AdjustTakerParams calldata p, address owner)
        external
        returns (bool burn)
    {
        Position memory pos = s.positions[p.posId];
        Taker memory taker = s.takers[p.posId];

        Snapshot memory snap = accrue(s, poolId);

        if (p.marginDelta > 0) transferMargin(s, p.marginDelta, msg.sender);

        SwapResult memory sr = PerpAmmLogic.swap(s, poolId, p.perpDelta, snap, false);
        _checkTakerAmountLimits(sr.delta, p.amt1Limit);
        require(sr.totalFeeAmt.toUint256() <= p.maxTotalFee, Errors.MaxTotalFeeExceeded());

        int128 oldPerpBalance = pos.delta.amount0();
        Delta netDelta = pos.delta + sr.delta;
        applyTakerSwapState(s, poolId, snap, oldPerpBalance, netDelta.amount0(), sr);

        (int256 accruedFees, int256 funding, uint256 util) = takerFeesAccrued(s, taker, pos);
        uint256 reserveCredit = realizeReserve(s, p.posId, taker, pos.delta.amount0());
        int256 preSettledMargin = pos.margin.toInt256() - accruedFees;
        int256 netMargin = preSettledMargin + p.marginDelta - sr.totalFeeAmt;
        removeSwapFeesFromMargin(s, sr);
        removeReserveFromMargin(s, reserveCredit);

        (uint256 preVal, int256 prePnl) = valPnl(pos.delta, snap.markPrice);

        pos.delta = netDelta;
        pos.lastCumlFundingX96 = s.cumls.fundingX96;
        PerpFundingLogic.changeBase(s.fundingState, sr.delta.amount0());
        taker = currentTaker(s);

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
            _checkActionHealth({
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
            emit IPerp.TakerAdjusted(p.posId, owner, p.marginDelta, sr, funding, util);
        } else {
            int256 equity = netMargin + netDelta.amount1();
            require(equity >= 0, Errors.NegativeEquity());
            closeTaker(s, msg.sender, p.posId, equity.toUint256());
            burn = true;
            emit IPerp.TakerClosed(p.posId, owner, p.marginDelta, sr, funding, util);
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
        uint256 longFeeX96 = cumls.longUtilPaymentsX96 - s.cumls.longUtilPaymentsX96;
        uint256 shortFeeX96 = cumls.shortUtilPaymentsX96 - s.cumls.shortUtilPaymentsX96;
        s.cumls = cumls;
        PerpUtilizationLogic.accrue(s, poolId, longFeeX96, shortFeeX96);
        emit IPerp.CumulativesAccrued(s.cumls);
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

    function refreshRatesAndEmas(
        PerpStorage storage s,
        PoolId poolId,
        PricePair memory newSpots,
        PricePair memory newEmas
    ) public {
        Rates memory newRates;

        newRates.lastTouch = uint40(block.timestamp);
        s.emas = newEmas;
        newRates.lastMark = _markPrice(s.modules.pricing, newSpots, s.emas);

        PerpUtilizationLogic.refresh(s, poolId, newRates.lastMark, newSpots, newEmas);

        // Utilization is intentionally floored to E6 precision before it reaches the fees module. The discarded
        // fraction is strictly less than one ppm, and positive utilization below one ppm is represented as zero.
        uint256 longUtil = utilization(s.oi.long, s.cap.long);
        uint256 shortUtil = utilization(s.oi.short, s.cap.short);

        (newRates.longUtilFeePerDay, newRates.shortUtilFeePerDay) = s.modules.fees.utilFees(longUtil, shortUtil);
        newRates.fundingPerDay = s.modules.funding.funding(newSpots, s.emas, newRates.lastMark);

        s.rates = newRates;
        emit IPerp.RatesAndEmasRefreshed(newRates, s.emas);
    }

    function utilization(uint128 oi, uint128 capacity) internal pure returns (uint256) {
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

        Rates memory lastRates = s.rates;
        uint256 dt = block.timestamp - lastRates.lastTouch;
        uint256 dtDays = dt.fullMulDiv(Q96, ONE_DAY);

        snap.emas = _calcEmas(s.emas, snap.spots, s.emaWindow, dt);
        snap.markPrice = _markPrice(s.modules.pricing, snap.spots, snap.emas);

        cumls = s.cumls;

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

    function isHealthy(int256 equity, uint256 posVal, uint24 refMr) internal pure returns (bool) {
        return (equity <= 0 ? 0 : equity.toUint256().fullMulDiv(E6, posVal == 0 ? 1 : posVal)) >= refMr;
    }

    /// @dev The exposure-aware health gate for every voluntary open and adjustment (see MARGIN RATIOS docs). All
    /// inputs are measured at the action's frozen snapshot mark. postMargin and postPnl are the settled margin and
    /// unrealized PnL of the resulting position: the initial-margin branch admits on admissionEquity(postMargin,
    /// postPnl), while the repair branch compares ordinary economic equity. Opens pass repairEligible = false —
    /// there is no prior position to repair — which makes the pre-action inputs irrelevant.
    function _checkActionHealth(
        uint24 initMr,
        bool repairEligible,
        int256 preEquity,
        uint256 preVal,
        int256 postMargin,
        int256 postPnl,
        uint256 postVal
    ) private pure {
        require(
            isHealthy(admissionEquity(postMargin, postPnl), postVal, initMr)
                || (repairEligible && _healthNotWorse(preEquity, preVal, postMargin + postPnl, postVal)),
            Errors.MarginRatioTooLow()
        );
    }

    function _checkMakerAmountLimits(int128 liqDelta, Delta delta, uint256 amt0Limit, uint256 amt1Limit) private pure {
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
            longX64 = PerpTickLogic.getAmount0X64(sqrtPriceLower, sqrtPriceUpper, liquidity);
        } else if (sqrtAmmPrice < sqrtPriceUpper) {
            longX64 = PerpTickLogic.getAmount0X64(sqrtAmmPrice, sqrtPriceUpper, liquidity);
            shortX64 = PerpTickLogic.getAmount0X64(sqrtPriceLower, sqrtAmmPrice, liquidity);
        } else {
            shortX64 = PerpTickLogic.getAmount0X64(sqrtPriceLower, sqrtPriceUpper, liquidity);
        }
    }

    /// @dev Preserve the minimum whole-perp contribution required for liquidity additions.
    function _checkCapacityIncrement(Capacity memory cap) private pure {
        require(cap.long != 0 || cap.short != 0, Errors.ZeroCapacity());
    }

    /*//////////////////////////////////////////////////////////////////////////
                             OPEN INTEREST AND SOLVENCY
    //////////////////////////////////////////////////////////////////////////*/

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
        // Accumulate with checked arithmetic so the running total can never silently wrap a uint128 (L-01):
        // `toUint128()` caps a single event and the checked `+=` caps the cumulative total. A revert at the
        // uint128 ceiling is strictly safer than a wrap, which would under-haircut later withdrawals.
        s.solvencyState.badDebt += uncovered.toUint128();
        emit IPerp.BadDebtAccounted(badDebt, insurance, 0, s.solvencyState.badDebt);
    }

    function applyTakerSwapState(
        PerpStorage storage s,
        PoolId poolId,
        Snapshot memory snap,
        int128 oldPerpDelta,
        int128 newPerpDelta,
        SwapResult memory sr
    ) internal {
        updateOpenInterest(s, oldPerpDelta, newPerpDelta);
        PricePair memory newSpots = PricePair({ammPrice: uint128(sr.ammPrice), index: snap.spots.index});
        refreshRatesAndEmas(s, poolId, newSpots, snap.emas);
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

        _checkPhysicalCapacity(openInterest, s.physicalCap);
        s.oi = openInterest;
        emit IPerp.OpenInterestUpdated(openInterest);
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

        int256 fundingDivSqrtAmmPriceX192 =
            makerFunding.divSqrtPriceWithinX192 - maker.lastCumlFunding.divSqrtPriceWithinX192;
        int256 deltaCumlFundingWithinX96 = makerFunding.withinX96 - maker.lastCumlFunding.withinX96;
        int256 fundingDivSqrtUpperX192 =
            deltaCumlFundingWithinX96.sFullMulDiv(PerpFundingLogic.inverseSqrtPriceX96(sqrtPriceU), 1, false);
        int256 fundingWithin =
            maker.liquidity.toInt256().sFullMulDiv(fundingDivSqrtAmmPriceX192 - fundingDivSqrtUpperX192, Q192, true);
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
            util = perpDelta.abs().fullMulDivUp(cumls.longUtilPaymentsX96 - taker.lastLongUtilPaymentsX96, Q96);
        } else if (perpDelta < 0) {
            util = perpDelta.abs().fullMulDivUp(cumls.shortUtilPaymentsX96 - taker.lastShortUtilPaymentsX96, Q96);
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
        if (!_isTickInitialized(poolId, tickA)) {
            delete s.ticks[tickA];
            emit IPerp.TickDeleted(tickA);
        }

        if (!_isTickInitialized(poolId, tickB)) {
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

    function _initTick(PerpStorage storage s, int24 tick, int24 currentTick) private {
        if (tick <= currentTick) {
            s.ticks[tick].cumlFundingOppX96 = s.cumls.fundingX96;
            s.ticks[tick].cumlFundingDivSqrtPOppX192 = s.cumls.fundingDivSqrtPX192;
            s.ticks[tick].lpFeeGrowthOutsideX128 = s.cumls.lpFeeGrowthGlobalX128;
        }

        emit IPerp.TickInitialized(tick, s.ticks[tick].cumlFundingOppX96, s.ticks[tick].cumlFundingDivSqrtPOppX192);
    }

    function _isTickInitialized(PoolId poolId, int24 tick) private view returns (bool) {
        (uint128 tickLowerLiquidityGrossBefore,,,) = StateLibrary.getTickInfo(POOL_MANAGER, poolId, tick);
        return tickLowerLiquidityGrossBefore > 0;
    }

    /*//////////////////////////////////////////////////////////////////////////
                                      FUNDING
    //////////////////////////////////////////////////////////////////////////*/

    function makerCumlFunding(PerpStorage storage s, int24 lowerTick, int24 upperTick, int24 currentTick)
        internal
        view
        returns (MakerFunding memory makerFunding)
    {
        return makerCumlFunding(s, s.cumls, lowerTick, upperTick, currentTick);
    }

    /// @dev Memory-cumulatives variant shared with previewPosition (see makerFundingAccrued). Tick checkpoints are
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

        makerFunding.withinX96 = cumlFundingBelowUpperX96 - makerFunding.belowX96;
        makerFunding.divSqrtPriceWithinX192 = cumlFundingDivSqrtPBelowUpperX192 - cumlFundingDivSqrtPBelowLowerX192;
    }

    /*//////////////////////////////////////////////////////////////////////////
                                  SNAPSHOT HELPERS
    //////////////////////////////////////////////////////////////////////////*/

    function currentTaker(PerpStorage storage s) internal view returns (Taker memory) {
        return Taker({
            lastLongUtilPaymentsX96: s.cumls.longUtilPaymentsX96,
            lastShortUtilPaymentsX96: s.cumls.shortUtilPaymentsX96,
            lastLongReserveUtilPaymentsX96: s.cumls.longReserveUtilPaymentsX96,
            lastShortReserveUtilPaymentsX96: s.cumls.shortReserveUtilPaymentsX96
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

        _checkPhysicalCapacity(s.oi, phys);
        emit IPerp.PhysicalCapacityUpdated(phys);
    }

    /// @dev Debits old maker geometry and credits new geometry, then checks OI coverage once. Used by
    /// moveMaker so a remove-then-add does not false-revert mid-move when intermediate coverage dips.
    /// Clear rotation residue if the removal emptied the maker book before replacement liquidity was added.
    function updatePhysicalCapacityNet(
        PerpStorage storage s,
        uint256 removeLongX64,
        uint256 removeShortX64,
        uint256 addLongX64,
        uint256 addShortX64,
        bool removedLastMaker
    ) internal {
        PhysicalCapacity memory phys;
        if (!removedLastMaker) {
            phys = s.physicalCap;
            phys.longCloseX64 -= removeShortX64.min(phys.longCloseX64);
            phys.shortCloseX64 -= removeLongX64.min(phys.shortCloseX64);
        }
        phys.longCloseX64 += addShortX64;
        phys.shortCloseX64 += addLongX64;
        s.physicalCap = phys;

        _checkPhysicalCapacity(s.oi, phys);
        emit IPerp.PhysicalCapacityUpdated(phys);
    }

    /// @dev Each side's open interest must stay within the perp the pool can physically execute in its
    /// closing direction. Checked on both sides after every pool mutation and OI change, because an action
    /// on one side can consume the depth the other needs to close.
    function _checkPhysicalCapacity(OpenInterest memory oi, PhysicalCapacity memory phys) private pure {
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
