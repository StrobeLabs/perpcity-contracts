// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IFees} from "../interfaces/modules/IFees.sol";
import {IFunding} from "../interfaces/modules/IFunding.sol";
import {IPricing} from "../interfaces/modules/IPricing.sol";
import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";
import {IPriceImpact} from "../interfaces/modules/IPriceImpact.sol";
import {IMarginRatios} from "../interfaces/modules/IMarginRatios.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";

/// @dev Shared protocol structs.
///
/// Units:
/// - Prices are scaled by 2^96.
/// - Fractional funding base and maker inventory are base atoms scaled by 2^96.
/// - Margin, USD deltas, and fees use USDC decimals.
/// - Fee and margin-ratio parameters are scaled by 1e6.
/// - Funding and utilization rates are scaled by 1e18 per day.
///
/// BalanceDelta sign convention:
/// - amount0 is the perp balance.
/// - amount1 is the USD balance.
/// - Positive values are assets held by the position.
/// - Negative values are debts owed by the position.

/*//////////////////////////////////////////////////////////////////////////
                         CONFIGURATION AND CONTEXT
//////////////////////////////////////////////////////////////////////////*/

/// @notice Lifecycle status of an escrowed claim.
enum ClaimStatus {
    None,
    Pending,
    Completed,
    Cancelled
}

/// @notice An escrowed payout awaiting its challenge window.
struct Claim {
    /// @dev Amount escrowed at creation.
    uint128 originalAmount;
    /// @dev Releasable amount; only the guardian may decrease it.
    uint128 currentAmount;
    /// @dev Immutable payout recipient.
    address recipient;
    /// @dev Creation timestamp; readiness derives from this plus the market's current challenge window.
    uint48 createdAt;
    /// @dev Lifecycle status.
    ClaimStatus status;
    /// @dev Whether the guardian has paused this specific claim.
    bool paused;
}

/// @notice Token-bucket configuration bounding a market's instant USDC egress.
struct ExitRateLimit {
    /// @dev Maximum accumulated instant-withdrawal capacity.
    uint128 capacity;
    /// @dev Currently available instant-withdrawal capacity; never exceeds capacity.
    uint128 available;
    /// @dev Capacity restored per second, saturating at capacity.
    uint128 refillPerSecond;
    /// @dev Timestamp of the last refill accrual.
    uint48 lastUpdated;
}

/// @dev Trusted module set that parameterizes market behavior.
struct Modules {
    IBeacon beacon;
    IFees fees;
    IFunding funding;
    IMarginRatios marginRatios;
    IPriceImpact priceImpact;
    IPricing pricing;
}

/// @dev Per-market withdrawal-controller configuration, supplied by the market creator at creation.
struct WithdrawalConfig {
    /// @dev Maximum instant-withdrawal burst.
    uint128 capacity;
    /// @dev Instant capacity restored per second.
    uint128 refillPerSecond;
    /// @dev Delay a queued claim waits before it may be released.
    uint48 challengeWindow;
}

/*//////////////////////////////////////////////////////////////////////////
                                ROOT STORAGE
//////////////////////////////////////////////////////////////////////////*/

/// @dev Persistent state for one perp market. Stored once in Perp and passed by storage pointer into PerpLogic.
struct PerpStorage {
    /// @dev Trusted module set; swapped only by the governor.
    Modules modules;
    mapping(uint256 => Position) positions;
    mapping(uint256 => Maker) makers;
    mapping(uint256 => Taker) takers;
    mapping(int24 => TickInfo) ticks;
    FeeFund feeFund;
    SolvencyState solvencyState;
    OpenInterest oi;
    Capacity cap;
    PhysicalCapacity physicalCap;
    PricePair emas;
    Cumulatives cumls;
    Rates rates;
    /// @dev Routes every external USDC payout; the zero address disables routing (payouts wire directly).
    address withdrawalController;
    /// @dev The market's delayed authority: loosens withdrawal protections and rotates the controller.
    address governor;
    /// @dev When false (the default), only the market owner may donate; when true, anyone may.
    bool permissionlessDonationsEnabled;
    /// @dev The EMA window in seconds: the decay timescale for the index and AMM-price EMAs.
    uint24 emaWindow;
    /// @dev The max beacon-observation age in seconds accepted by accrual beacon reads.
    uint32 latency;
    /// @dev The next position id to be minted. Shares its slot with `protocolFee`.
    uint64 nextPosId;
    /// @dev The protocol fee synced from the ProtocolFeeManager. Bounded by `MAX_PROTOCOL_FEE`.
    uint24 protocolFee;
    /// @dev Hard cap on the market's accounted TVL; fresh USDC ingress above it reverts. Escrowed claims are
    /// treated as already exited, so they do not count toward the cap.
    uint256 tvlCap;
    /// @dev Exact sums of the funding ledger, maintained without iterating positions.
    FundingState fundingState;
    /// @dev Strict bounds used to allocate the elapsed utilization interval.
    UtilizationBand utilizationBand;
}

/*//////////////////////////////////////////////////////////////////////////
                               POSITION STATE
//////////////////////////////////////////////////////////////////////////*/

/// @dev Maker-specific state for an active liquidity range.
struct Maker {
    int24 tickLower;
    int24 tickUpper;
    uint128 liquidity;
    uint256 lastLpFeeGrowthInsideX128;
    /// @dev Funding checkpoints for range-based maker exposure.
    MakerFunding lastCumlFunding;
    /// @dev Global funding reconciliation checkpoint while this position supplies liquidity.
    int256 lastFundingCorrectionX128;
}

/// @dev Base position state shared by makers and takers. Risk thresholds are not stored: every health,
/// liquidation, and backstop check reads the live MarginRatios module for the position's current side
/// (see IMarginRatios LIVE SEMANTICS). Existence is `owner != address(0)`, never `margin != 0`.
/// `owner` and `margin` pack into one slot (160 + 96 = 256).
struct Position {
    /// @dev Signed perp and USD inventory or debt.
    BalanceDelta delta;
    /// @dev Recorded position owner; the zero address means no active position for this id.
    address owner;
    /// @dev Settled collateral backing the position. Capped at uint96 so it packs with `owner`.
    uint96 margin;
    /// @dev Funding checkpoint for base perp exposure.
    int256 lastCumlFundingX96;
    /// @dev Fractional base balance used only for funding, in base atoms times 2^96. It survives maker
    /// conversion; delta remains the raw pool balance used for PnL, margin, capacity, and execution.
    int256 fundingBaseX96;
}

/// @dev Taker-specific checkpoints for utilization fees.
struct Taker {
    uint256 lastLongUtilPaymentsX96;
    uint256 lastShortUtilPaymentsX96;
    uint256 lastLongReserveUtilPaymentsX96;
    uint256 lastShortReserveUtilPaymentsX96;
}

/*//////////////////////////////////////////////////////////////////////////
                           AGGREGATE MARKET STATE
//////////////////////////////////////////////////////////////////////////*/

/// @dev Current strict-band closing capacity, used only for utilization economics.
struct Capacity {
    uint128 long;
    uint128 short;
}

/// @dev Accrued protocol-owned and market-owned fee balances. Insurance is a reserve bucket separate from
/// withdrawable active collateral until it absorbs losses, at which point covered loss is credited into totalMargin.
struct FeeFund {
    uint80 insurance;
    uint80 creatorFees;
    uint80 protocolFees;
}

/// @dev Maintained sums of all active positions' fundingBaseX96 and makers' fractional inventory and
/// liquidity. Inventory is linear in liquidity using one quantized inverse-sqrt-price basis per price.
struct FundingState {
    int256 baseX96;
    int256 inventoryX96;
    uint256 makerLiquidity;
}

/// @dev Current taker open interest by side.
struct OpenInterest {
    uint128 long;
    uint128 short;
}

/// @dev Perp amounts the pool can physically execute in each closing direction, at X64 sub-atom precision:
/// longCloseX64 for long-closing sells into ranges at or below the AMM price, shortCloseX64 for short-closing
/// buys from ranges above it. Maker changes credit or debit at the current AMM price and swaps rotate the
/// filled amount between directions. This ledger is independent of the strict utilization band.
struct PhysicalCapacity {
    uint256 longCloseX64;
    uint256 shortCloseX64;
}

/// @dev Market-level solvency state used for bad debt socialization. totalMargin tracks withdrawable active collateral,
/// including settled margin, unclaimed position profits, and insurance reserves consumed to cover realized losses.
struct SolvencyState {
    uint128 badDebt;
    uint128 totalMargin;
}

/// @dev Cached strict price-impact band for prospective utilization allocation.
struct UtilizationBand {
    uint160 lower;
    uint160 upper;
}

/* ORACLE, RATE, AND CUMULATIVE ACCOUNTING */

/// @dev Global cumulative values used to settle funding and utilization fees.
struct Cumulatives {
    int256 fundingX96;
    /// @dev Integral of fundingX96 times the Q96 inverse-sqrt-price basis, without intermediate division.
    int256 fundingDivSqrtPX192;
    uint256 lpFeeGrowthGlobalX128;
    uint256 longUtilPaymentsX96;
    uint256 shortUtilPaymentsX96;
    uint256 longReserveUtilPaymentsX96;
    uint256 shortReserveUtilPaymentsX96;
    /// @dev Signed quote-atom correction per unit of total maker liquidity, scaled by 2^128.
    int256 fundingCorrectionX128;
}

/// @dev Cumulative funding values needed to settle maker range exposure.
struct MakerFunding {
    int256 belowX96;
    int256 withinX96;
    int256 divSqrtPriceWithinX192;
}

/// @dev AMM and index price pair, scaled by 2^96.
struct PricePair {
    uint128 ammPrice;
    uint128 index;
}

/// @dev Current funding and utilization fees per day, scaled by 1e18.
struct Rates {
    int88 fundingPerDay;
    uint64 longUtilFeePerDay;
    uint64 shortUtilFeePerDay;
    uint40 lastTouch;
    /// @dev Mark price cached at lastTouch and used for utilization accrual until the next refresh.
    uint256 lastMark;
}

/// @dev Per-tick growth state used to calculate maker fees inside a liquidity range.
struct TickInfo {
    int256 cumlFundingOppX96;
    int256 cumlFundingDivSqrtPOppX192;
    uint256 lpFeeGrowthOutsideX128;
}

/*//////////////////////////////////////////////////////////////////////////
                          TEMPORARY EXECUTION DATA
//////////////////////////////////////////////////////////////////////////*/

/// @dev Walk position for a virtual, fee-only traversal of the pool's initialized ticks.
struct Cursor {
    uint160 price;
    int24 tick;
    uint128 liquidity;
}

/// @dev Fee-module rates cached for a constant-liquidity swap segment.
struct FeeQuote {
    uint128 liquidity;
    uint24 creatorFee;
    uint24 insuranceFee;
    uint24 lpFee;
}

/// @dev Read-only settled preview of a position's current economic state, returned by Perp.previewPosition.
/// Pending values are accrued to the current block without mutating state, using the same lazy-accrual math the
/// write paths settle with. settledMargin and equity are signed: a preview can report a deficit that the write
/// paths would instead revert on or fold into other accounting.
struct PositionPreview {
    bool isMaker;
    /// @dev Mark price the preview was evaluated at, scaled by 2^96.
    uint256 markPrice;
    /// @dev Stored margin plus combined LP/utilization earnings minus pending funding (maker), or minus
    /// pending funding and utilization payments (taker).
    int256 settledMargin;
    /// @dev Combined LP and utilization earnings credited on settlement. Always 0 for takers.
    uint256 pendingLpFees;
    /// @dev Pending funding since the position's checkpoint; positive is owed by the position.
    int256 pendingFunding;
    /// @dev Total utilization payments owed by takers. Maker earnings are included in pendingLpFees.
    uint256 pendingUtil;
    /// @dev Reserve-directed portion of pendingUtil; not an additional charge.
    uint256 pendingReserveUtil;
    /// @dev Position value at markPrice.
    uint256 value;
    int256 unrealizedPnl;
    /// @dev settledMargin + unrealizedPnl.
    int256 equity;
    /// @dev Whether cash-backed equity (settledMargin plus unrealizedPnl only when negative) meets the live initial
    /// margin ratio for the position's current side.
    bool meetsInitialMargin;
    /// @dev Whether a full-size liquidation is currently eligible. The gate subtracts the nominal fee; the
    /// action can still revert for other reasons (e.g. physical capacity or price impact).
    bool liquidatable;
    /// @dev Whether the position is below its backstop threshold.
    bool backstoppable;
    /// @dev Full-size nominal fee; maker previews exclude residual taker value and V4 rounding loss.
    uint256 nominalLiqFee;
    /// @dev Nominal fee capped at positive equity, less the residual's taker liquidation buffer for makers.
    uint256 payableLiqFee;
}

/// @dev One constant-liquidity step of a virtual tick traversal. crossed marks a step that ends on an initialized tick.
struct Segment {
    uint160 lower;
    uint160 upper;
    uint128 liquidity;
    uint256 capacityX64;
    int24 tick;
    bool crossed;
}

/// @dev One bitmap word cached only for a single pool traversal, during which liquidity cannot change.
struct BitmapCache {
    uint256 key;
    uint256 word;
}

/// @dev Memory-only linked-list node for a visited utilization segment.
struct Step {
    Segment segment;
    uint256 previous;
}

/// @dev Accrued market snapshot reused during one state transition.
struct Snapshot {
    int24 tick;
    uint160 sqrtAmmPrice;
    PricePair spots;
    PricePair emas;
    uint256 markPrice;
}

/// @dev Swap fees accumulated across the filled liquidity segments before final rounding.
struct SwapFeeTotals {
    uint256 lpFeeAmt;
    uint256 creatorFeeNumerator;
    uint256 insuranceFeeNumerator;
}

/// @dev Result of a taker swap plus fees charged on the swap's USD volume.
struct SwapResult {
    BalanceDelta delta;
    uint256 ammPrice;
    int256 totalFeeAmt;
    uint256 lpFeeAmt;
    uint256 protocolFeeAmt;
    uint256 creatorFeeAmt;
    uint256 insuranceFeeAmt;
    // portion of protocol+creator+insurance fees credited to the fee fund after bad-debt repayment
    uint256 feeFundFeeAmt;
}

/*//////////////////////////////////////////////////////////////////////////
                         EXTERNAL ACTION PARAMETERS
//////////////////////////////////////////////////////////////////////////*/

/// @dev Adjusts maker margin and liquidity. For removals, amt*Limit are min or max amounts of underlying accounting
/// tokens to receive or pay.
struct AdjustMakerParams {
    uint256 posId;
    int128 marginDelta;
    int128 liquidityDelta;
    uint256 amt0Limit;
    uint256 amt1Limit;
    uint64 deadline;
}

/// @dev Atomically rewrites a maker's tick range on the same posId. removeAmt*Min bound the remove leg;
/// addAmt*Max bound the add leg. marginDelta defaults to 0; payouts still route through transferMargin.
struct MoveMakerParams {
    uint256 posId;
    int24 tickLower;
    int24 tickUpper;
    uint128 liquidity;
    uint256 removeAmt0Min;
    uint256 removeAmt1Min;
    uint256 addAmt0Max;
    uint256 addAmt1Max;
    int128 marginDelta;
    uint64 deadline;
}

/// @dev Bundled module reads for off-chain / preview callers. Write paths must not cache these across mutate
/// boundaries; settlement still calls each module at today's sites.
struct ModuleReads {
    uint128 beaconIndex;
    uint256 beaconUpdatedAt;
    uint256 markPrice;
    uint24 creatorFee;
    uint24 insuranceFee;
    uint24 lpFee;
    uint64 longUtilFeePerDay;
    uint64 shortUtilFeePerDay;
    int88 fundingPerDay;
    uint24 makerInitMr;
    uint24 makerLiqMr;
    uint24 makerBackstopMr;
    uint24 takerInitMr;
    uint24 takerLiqMr;
    uint24 takerBackstopMr;
    uint256 impactLower;
    uint256 impactUpper;
}

/// @dev Adjusts taker margin and exposure. amt1Limit is max or min USD to pay or receive for buys or sells.
/// maxTotalFee bounds the total swap fee. reduceOnly is evaluated on stored amount0 + perpDelta before accrue.
struct AdjustTakerParams {
    uint256 posId;
    int128 marginDelta;
    int256 perpDelta;
    uint256 amt1Limit;
    uint256 maxTotalFee;
    bool reduceOnly;
    uint64 deadline;
}

/// @dev Opens maker liquidity. maxAmt* are maximum amounts of underlying accounting tokens to deposit or borrow.
/// margin is stored as uint128 but must not exceed type(int128).max because collateral transfers use signed deltas.
struct OpenMakerParams {
    address holder;
    uint128 margin;
    int24 tickLower;
    int24 tickUpper;
    uint128 liquidity;
    uint256 maxAmt0In;
    uint256 maxAmt1In;
    uint64 deadline;
}

/// @dev Opens taker exposure. amt1Limit is max or min USD to pay or receive for buys or sells. maxTotalFee bounds the
/// total swap fee. margin is stored as uint128 but must not exceed type(int128).max because collateral transfers use
/// signed deltas.
struct OpenTakerParams {
    address holder;
    uint128 margin;
    int256 perpDelta;
    uint256 amt1Limit;
    uint256 maxTotalFee;
    uint64 deadline;
}
