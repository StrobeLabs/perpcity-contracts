// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { IBeacon } from "@strobe/beacons/src/interfaces/IBeacon.sol";
import { BalanceDelta } from "@uniswap/v4-core/src/types/BalanceDelta.sol";

import { IFees } from "../interfaces/modules/IFees.sol";
import { IFunding } from "../interfaces/modules/IFunding.sol";
import { IMarginRatios } from "../interfaces/modules/IMarginRatios.sol";
import { IPriceImpact } from "../interfaces/modules/IPriceImpact.sol";
import { IPricing } from "../interfaces/modules/IPricing.sol";

/// @dev Shared protocol structs.
///
/// Units:
/// - Prices are scaled by 2^96.
/// - Fractional funding base and maker inventory are base atoms scaled by 2^96.
/// - Margin, USD deltas, and fees use USDC decimals.
/// - Fee and margin-ratio parameters are scaled by 1e6.
/// - Funding and utilization rates are scaled by 1e18 per day.
/// - Square root prices are scaled by 2^96; fee growth by 2^128; physical capacity by 2^64.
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
/// @custom:value0 None No claim has been created for this ID.
/// @custom:value1 Pending The claim remains escrowed and may be released or reduced.
/// @custom:value2 Completed The claim has been released in full.
/// @custom:value3 Cancelled The guardian reduced the claim to zero.
enum ClaimStatus {
    None,
    Pending,
    Completed,
    Cancelled
}

/// @notice An escrowed USDC payout awaiting its current challenge window.
/// @param originalAmount The USDC amount escrowed at creation.
/// @param currentAmount The USDC amount still releasable; only the guardian may decrease it.
/// @param recipient The immutable payout recipient.
/// @param createdAt The creation timestamp in seconds; readiness uses this controller's current challenge window.
/// @param status Lifecycle status.
/// @param paused Whether the guardian has paused this specific claim.
struct Claim {
    uint128 originalAmount;
    uint128 currentAmount;
    address recipient;
    uint48 createdAt;
    ClaimStatus status;
    bool paused;
}

/// @notice A saturating token bucket bounding instant USDC payouts.
/// @param capacity The maximum instant-withdrawal capacity in USDC decimals.
/// @param available The available instant-withdrawal capacity in USDC decimals; never exceeds capacity.
/// @param refillPerSecond The USDC capacity restored per second, saturating at capacity.
/// @param lastUpdated Timestamp of the last refill accrual.
struct ExitRateLimit {
    uint128 capacity;
    uint128 available;
    uint128 refillPerSecond;
    uint48 lastUpdated;
}

/// @notice The trusted modules configuring a market.
/// @param beacon The trusted index oracle.
/// @param fees The trusted swap, liquidation, and utilization fee module.
/// @param funding The trusted daily funding module.
/// @param marginRatios The trusted live margin-ratio module.
/// @param priceImpact The trusted swap-price bound module.
/// @param pricing The trusted mark-price module.
struct Modules {
    IBeacon beacon;
    IFees fees;
    IFunding funding;
    IMarginRatios marginRatios;
    IPriceImpact priceImpact;
    IPricing pricing;
}

/// @notice The creator-supplied withdrawal limits and claim delay.
/// @param capacity The maximum instant-withdrawal burst in USDC decimals.
/// @param refillPerSecond The instant USDC capacity restored per second.
/// @param challengeWindow The claim release delay in seconds.
struct WithdrawalConfig {
    uint128 capacity;
    uint128 refillPerSecond;
    uint48 challengeWindow;
}

/*//////////////////////////////////////////////////////////////////////////
                                ROOT STORAGE
//////////////////////////////////////////////////////////////////////////*/

/// @notice Persistent market state passed by storage pointer to the logic libraries.
/// @param modules Trusted module set; swapped only by the governor.
/// @param positions The position balances and funding checkpoints by position ID.
/// @param makers The maker ranges and fee checkpoints by position ID.
/// @param takers The taker utilization checkpoints by position ID.
/// @param ticks The per-tick funding and fee outside-growth checkpoints.
/// @param feeFund The insurance, creator, and protocol fee balances.
/// @param solvencyState The outstanding bad debt and active-collateral ledger.
/// @param oi The long and short taker open interest in perp atoms.
/// @param cap The cached strict-band closing capacity used for utilization fees.
/// @param physicalCap The full-book physical closing-capacity ledger.
/// @param emas The AMM-price and index EMAs, scaled by 2^96.
/// @param cumls The market cumulatives used for settlement.
/// @param rates The cached daily rates, mark price, and last-touch timestamp.
/// @param withdrawalController The accounted-payout controller; zero sends payouts directly.
/// @param governor The market's delayed authority: loosens withdrawal protections and rotates the controller.
/// @param permissionlessDonationsEnabled When false (the default), only the market owner may donate; when true,
/// anyone may.
///
/// @param emaWindow The EMA window in seconds: the decay timescale for the index and AMM-price EMAs.
/// @param latency The max beacon-observation age in seconds accepted by accrual beacon reads.
/// @param nextPosId The next position ID to allocate.
/// @param protocolFee The cached protocol fee, scaled by 1e6.
/// @param tvlCap Hard cap on the market's accounted TVL; fresh USDC ingress above it reverts. Escrowed claims are
/// treated as already exited, so they do not count toward the cap.
///
/// @param fundingState Exact sums of the funding ledger, maintained without iterating positions.
/// @param utilizationBand Strict bounds used to allocate the elapsed utilization interval.
struct PerpStorage {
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
    address withdrawalController;
    address governor;
    bool permissionlessDonationsEnabled;
    uint24 emaWindow;
    uint32 latency;
    uint256 nextPosId;
    uint256 protocolFee;
    uint256 tvlCap;
    FundingState fundingState;
    UtilizationBand utilizationBand;
}

/*//////////////////////////////////////////////////////////////////////////
                               POSITION STATE
//////////////////////////////////////////////////////////////////////////*/

/// @notice A maker range and its settlement checkpoints.
/// @param tickLower The inclusive lower tick of the maker range.
/// @param tickUpper The exclusive upper tick of the maker range.
/// @param liquidity The position's remaining range liquidity.
/// @param lastLpFeeGrowthInsideX128 The last combined LP and utilization fee-growth checkpoint, scaled by 2^128.
/// @param lastCumlFunding Funding checkpoints for range-based maker exposure.
/// @param lastFundingCorrectionX128 Global funding reconciliation checkpoint while this position supplies
/// liquidity.
struct Maker {
    int24 tickLower;
    int24 tickUpper;
    uint128 liquidity;
    uint256 lastLpFeeGrowthInsideX128;
    MakerFunding lastCumlFunding;
    int256 lastFundingCorrectionX128;
}

/// @notice Position balances and funding checkpoint; risk ratios are read live from the module.
/// @param delta Signed perp and USD inventory or debt.
/// @param margin The settled collateral in USDC decimals.
/// @param lastCumlFundingX96 Funding checkpoint for base perp exposure.
struct Position {
    BalanceDelta delta;
    uint128 margin;
    int256 lastCumlFundingX96;
}

/// @notice Side-specific utilization checkpoints selected by the sign of the position's perp balance.
/// @param lastUtilPaymentsX96 The last total utilization payment per perp atom for the position's side, scaled by
/// 2^96.
///
/// @param lastReserveUtilPaymentsX96 The last reserve payment per perp atom for the position's side, scaled by
/// 2^96.
struct Taker {
    uint256 lastUtilPaymentsX96;
    uint256 lastReserveUtilPaymentsX96;
}

/*//////////////////////////////////////////////////////////////////////////
                           AGGREGATE MARKET STATE
//////////////////////////////////////////////////////////////////////////*/

/// @notice Strict-band closing capacity used for utilization fees, not admission limits.
/// @param long The eligible below-price room backing long closes, in perp atoms.
/// @param short The eligible above-price inventory backing short closes, in perp atoms.
struct Capacity {
    uint128 long;
    uint128 short;
}

/// @notice Finalized fee balances and insurance, separate from active collateral until insurance covers losses.
/// @param insurance The USDC reserve available to cover realized losses.
/// @param creatorFees The finalized creator-fee claim in USDC decimals.
/// @param protocolFees The finalized protocol-fee claim in USDC decimals.
struct FeeFund {
    uint80 insurance;
    uint80 creatorFees;
    uint80 protocolFees;
}

/// @notice Aggregate funded base and quantized maker inventory, maintained without iterating positions.
/// @param baseX96 The sum of active positions' raw perp balances, scaled by 2^96.
/// @param inventoryX96 The aggregate quantized maker perp inventory, scaled by 2^96.
/// @param makerLiquidity The total outstanding maker liquidity.
struct FundingState {
    int256 baseX96;
    int256 inventoryX96;
    uint256 makerLiquidity;
}

/// @notice Outstanding taker exposure by side.
/// @param long The long-side perp amount.
/// @param short The short-side perp amount.
struct OpenInterest {
    uint128 long;
    uint128 short;
}

/// @notice Full-book closing depth, independent of the utilization band and subject to pool rounding dust.
/// @param longCloseX64 The full-book depth backing long-closing sells, scaled by 2^64.
/// @param shortCloseX64 The full-book depth backing short-closing buys, scaled by 2^64.
struct PhysicalCapacity {
    uint256 longCloseX64;
    uint256 shortCloseX64;
}

/// @notice Market bad debt and active collateral, including unclaimed profits and insurance used to cover losses.
/// @param badDebt The uncovered realized loss in USDC decimals.
/// @param totalMargin The active collateral and unsettled claims in USDC decimals.
struct SolvencyState {
    uint128 badDebt;
    uint128 totalMargin;
}

/// @notice Cached strict square root price bounds, clamped to the global domain and packed into one slot.
/// @param lower The lower square root price, scaled by 2^96.
/// @param upper The upper square root price, scaled by 2^96.
struct UtilizationBand {
    uint128 lower;
    uint128 upper;
}

/*//////////////////////////////////////////////////////////////////////////
                  ORACLE, RATE, AND CUMULATIVE ACCOUNTING
//////////////////////////////////////////////////////////////////////////*/

/// @notice Global funding and utilization cumulatives used for position settlement.
/// @param fundingX96 The signed cumulative funding payment per perp atom, scaled by 2^96.
/// @param fundingDivSqrtPX192 Integral of fundingX96 times the Q96 inverse-sqrt-price basis, without intermediate
/// division.
///
/// @param lpFeeGrowthGlobalX128 The global combined LP and utilization fee growth per liquidity unit, scaled by
/// 2^128.
///
/// @param longUtilPaymentsX96 The total long-side utilization payment per perp atom, scaled by 2^96.
/// @param shortUtilPaymentsX96 The total short-side utilization payment per perp atom, scaled by 2^96.
/// @param longReserveUtilPaymentsX96 The reserve-directed long-side payment per perp atom, scaled by 2^96.
/// @param shortReserveUtilPaymentsX96 The reserve-directed short-side payment per perp atom, scaled by 2^96.
/// @param fundingCorrectionX128 Signed quote-atom correction per unit of total maker liquidity, scaled by 2^128.
struct Cumulatives {
    int256 fundingX96;
    int256 fundingDivSqrtPX192;
    uint256 lpFeeGrowthGlobalX128;
    uint256 longUtilPaymentsX96;
    uint256 shortUtilPaymentsX96;
    uint256 longReserveUtilPaymentsX96;
    uint256 shortReserveUtilPaymentsX96;
    int256 fundingCorrectionX128;
}

/// @notice Range-dependent funding checkpoints with the two within-range inventory terms stored combined.
/// @param belowX96 The cumulative funding accrued while price is below the maker range, scaled by 2^96.
/// @param withinInventoryX192 The within-range funding integral against `1/sqrt(P) - 1/sqrt(upper)`, scaled by
/// 2^192.
struct MakerFunding {
    int256 belowX96;
    int256 withinInventoryX192;
}

/// @notice An AMM price and index, both scaled by 2^96.
/// @param ammPrice The AMM price, scaled by 2^96.
/// @param index The index price, scaled by 2^96.
struct PricePair {
    uint128 ammPrice;
    uint128 index;
}

/// @notice Cached daily funding and utilization rates and the mark used for utilization accrual.
/// @param fundingPerDay The signed daily funding payment per perp, scaled by 1e18.
/// @param longUtilFeePerDay The daily long-side utilization rate, scaled by 1e18.
/// @param shortUtilFeePerDay The daily short-side utilization rate, scaled by 1e18.
/// @param lastTouch The timestamp at which the cached rates began applying.
/// @param lastMark The Q96 mark cached at lastTouch and used for utilization accrual until the next refresh.
struct Rates {
    int88 fundingPerDay;
    uint64 longUtilFeePerDay;
    uint64 shortUtilFeePerDay;
    uint40 lastTouch;
    uint256 lastMark;
}

/// @notice Per-tick outside growth used to reconstruct range funding and fee accrual.
/// @param cumlFundingOppX96 The cumulative funding on the opposite side of this tick, scaled by 2^96.
/// @param cumlFundingDivSqrtPOppX192 The opposite-side funding integral against inverse square root price, scaled
/// by 2^192.
///
/// @param lpFeeGrowthOutsideX128 The combined fee growth outside this tick, scaled by 2^128.
struct TickInfo {
    int256 cumlFundingOppX96;
    int256 cumlFundingDivSqrtPOppX192;
    uint256 lpFeeGrowthOutsideX128;
}

/*//////////////////////////////////////////////////////////////////////////
                          TEMPORARY EXECUTION DATA
//////////////////////////////////////////////////////////////////////////*/

/// @notice A memory cursor for virtual pool traversal.
/// @param price The current square root price, scaled by 2^96.
/// @param tick The current or crossed pool tick.
/// @param liquidity The pool liquidity active at the cursor.
struct Cursor {
    uint160 price;
    int24 tick;
    uint128 liquidity;
}

/// @notice Fee-module rates cached for a constant-liquidity swap segment.
/// @param protocolFee The cached protocol swap-fee rate, scaled by 1e6.
/// @param liquidity The active segment liquidity used to cache this fee quote.
/// @param creatorFee The creator swap-fee rate, scaled by 1e6.
/// @param insuranceFee The insurance swap-fee rate, scaled by 1e6.
/// @param lpFee The LP swap-fee rate, scaled by 1e6.
struct FeeQuote {
    uint256 protocolFee;
    uint128 liquidity;
    uint24 creatorFee;
    uint24 insuranceFee;
    uint24 lpFee;
}

/// @notice Position settlement and health flags accrued to the current block without storage writes.
/// @dev settledMargin and equity are signed and may report deficits that write paths reject or fold into debt.
/// @param isMaker Whether the position currently has nonzero maker liquidity.
/// @param markPrice Mark price the preview was evaluated at, scaled by 2^96.
/// @param settledMargin Stored margin plus combined LP/utilization earnings minus pending funding (maker), or minus
/// pending funding and utilization payments (taker).
///
/// @param pendingLpFees Combined LP and utilization earnings credited on settlement. Always 0 for takers.
/// @param pendingFunding Pending funding since the position's checkpoint; positive is owed by the position.
/// @param pendingUtil Total utilization payments owed by takers. Maker earnings are included in pendingLpFees.
/// @param pendingReserveUtil Reserve-directed portion of pendingUtil; not an additional charge.
/// @param value Position value at markPrice.
/// @param unrealizedPnl The unrealized PnL at mark, in USDC decimals.
/// @param equity settledMargin + unrealizedPnl.
/// @param meetsInitialMargin Whether cash-backed equity (settledMargin plus unrealizedPnl only when negative) meets
/// the live initial margin ratio for the position's current side.
///
/// @param liquidatable Whether a full-size liquidation is currently eligible. The gate subtracts the nominal fee;
/// the action can still revert for other reasons (e.g. physical capacity or price impact).
///
/// @param backstoppable Whether the position is below its backstop threshold.
/// @param nominalLiqFee Full-size nominal fee; maker previews exclude residual taker value and V4 rounding loss.
/// @param payableLiqFee The fee estimate before execution costs and payout haircuts. Caps the nominal fee at
/// equity minus the maker residual's taker liquidation buffer. Full-size taker previews have no residual reserve.
struct PositionPreview {
    bool isMaker;
    uint256 markPrice;
    int256 settledMargin;
    uint256 pendingLpFees;
    int256 pendingFunding;
    uint256 pendingUtil;
    uint256 pendingReserveUtil;
    uint256 value;
    int256 unrealizedPnl;
    int256 equity;
    bool meetsInitialMargin;
    bool liquidatable;
    bool backstoppable;
    uint256 nominalLiqFee;
    uint256 payableLiqFee;
}

/// @notice A constant-liquidity step in a virtual tick traversal.
/// @param lower The lower square root price, scaled by 2^96.
/// @param upper The upper square root price, scaled by 2^96.
/// @param liquidity The liquidity active throughout this price segment.
/// @param capacityX64 The segment's closing capacity, scaled by 2^64.
/// @param tick The reached bitmap boundary tick; meaningful when crossed is true.
/// @param crossed Whether the segment ends at an initialized tick.
struct Segment {
    uint160 lower;
    uint160 upper;
    uint128 liquidity;
    uint256 capacityX64;
    int24 tick;
    bool crossed;
}

/// @notice One bitmap word cached for a single traversal while pool liquidity is unchanged.
/// @param key The cached unsigned bitmap word position plus one; zero means empty.
/// @param word The cached pool tick-bitmap word.
struct BitmapCache {
    uint256 key;
    uint256 word;
}

/// @notice A memory-only node linking visited utilization segments.
/// @param segment The traversed constant-liquidity segment.
/// @param previous The memory pointer to the previous step; zero terminates the list.
struct Step {
    Segment segment;
    uint256 previous;
}

/// @notice The accrued prices and mark reused during one state transition.
/// @param tick The current or crossed pool tick.
/// @param sqrtAmmPrice The AMM square root price, scaled by 2^96.
/// @param spots The AMM spot price and index, scaled by 2^96.
/// @param emas The AMM-price and index EMAs, scaled by 2^96.
/// @param markPrice The mark price, scaled by 2^96.
struct Snapshot {
    int24 tick;
    uint160 sqrtAmmPrice;
    PricePair spots;
    PricePair emas;
    uint256 markPrice;
}

/// @notice Segment swap-fee totals accumulated before final creator and insurance rounding.
/// @param lpFeeAmt The nominal LP fee in USDC decimals.
/// @param creatorFeeNumerator The sum of segment USD volume times the E6 creator-fee rate.
/// @param insuranceFeeNumerator The sum of segment USD volume times the E6 insurance-fee rate.
struct SwapFeeTotals {
    uint256 lpFeeAmt;
    uint256 creatorFeeNumerator;
    uint256 insuranceFeeNumerator;
}

/// @notice The filled swap balances, final AMM price, and nominal and finalized swap fees.
/// @param delta The signed perp and USD accounting balances.
/// @param ammPrice The AMM price, scaled by 2^96.
/// @param totalFeeAmt The total nominal swap fee in USDC decimals.
/// @param lpFeeAmt The nominal LP fee in USDC decimals.
/// @param protocolFeeAmt The nominal protocol fee in USDC decimals.
/// @param creatorFeeAmt The nominal creator fee in USDC decimals.
/// @param insuranceFeeAmt The nominal insurance fee in USDC decimals.
/// @param feeFundFeeAmt The protocol, creator, and insurance fees finalized after socialization and debt repayment.
struct SwapResult {
    BalanceDelta delta;
    uint256 ammPrice;
    int256 totalFeeAmt;
    uint256 lpFeeAmt;
    uint256 protocolFeeAmt;
    uint256 creatorFeeAmt;
    uint256 insuranceFeeAmt;

    uint256 feeFundFeeAmt;
}

/*//////////////////////////////////////////////////////////////////////////
                         EXTERNAL ACTION PARAMETERS
//////////////////////////////////////////////////////////////////////////*/

/// @notice Changes to an existing maker's margin and liquidity.
/// @param posId The existing position ID.
/// @param marginDelta The USDC margin change; positive deposits and negative withdraws.
/// @param liquidityDelta The signed maker liquidity change.
/// @param amt0Limit The maximum absolute perp amount on an addition or minimum on a removal.
/// @param amt1Limit The maximum absolute USD amount on an addition or minimum on a removal.
/// @param deadline The latest accepted block timestamp in seconds.
struct AdjustMakerParams {
    uint256 posId;
    int128 marginDelta;
    int128 liquidityDelta;
    uint256 amt0Limit;
    uint256 amt1Limit;
    uint64 deadline;
}

/// @notice An atomic maker range replacement on the same position ID.
/// @param posId The existing position ID.
/// @param tickLower The inclusive lower tick of the maker range.
/// @param tickUpper The exclusive upper tick of the maker range.
/// @param liquidity The replacement range's final liquidity; must be nonzero and fit int128.
/// @param removeAmt0Min The minimum absolute perp amount returned by removing the old range.
/// @param removeAmt1Min The minimum absolute USD amount returned by removing the old range.
/// @param addAmt0Max The maximum absolute perp amount used to add the replacement range.
/// @param addAmt1Max The maximum absolute USD amount used to add the replacement range.
/// @param marginDelta The USDC margin change; positive deposits and negative withdraws.
/// @param deadline The latest accepted block timestamp in seconds.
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

/// @notice Changes to an existing taker's margin and exposure.
/// @param posId The existing position ID.
/// @param marginDelta The USDC margin change; positive deposits and negative withdraws.
/// @param perpDelta The exposure change in perp atoms; positive buys and negative sells.
/// @param amt1Limit The maximum USD amount paid or minimum USD amount received.
/// @param maxTotalFee The maximum total swap fee in USDC decimals.
/// @param reduceOnly Whether absolute exposure must not increase or flip side; checked before accrual.
/// @param deadline The latest accepted block timestamp in seconds.
struct AdjustTakerParams {
    uint256 posId;
    int128 marginDelta;
    int256 perpDelta;
    uint256 amt1Limit;
    uint256 maxTotalFee;
    bool reduceOnly;
    uint64 deadline;
}

/// @notice The owner, collateral, range, and limits for a new maker position.
/// @param holder The nonzero address recorded as the new position owner.
/// @param margin The USDC collateral; must fit int128 for signed transfers.
/// @param tickLower The inclusive lower tick of the maker range.
/// @param tickUpper The exclusive upper tick of the maker range.
/// @param liquidity The liquidity to add to the new range; must be nonzero and fit int128.
/// @param maxAmt0In The maximum absolute perp amount used to open the maker range.
/// @param maxAmt1In The maximum absolute USD amount used to open the maker range.
/// @param deadline The latest accepted block timestamp in seconds.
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

/// @notice The owner, collateral, exposure, and limits for a new taker position.
/// @param holder The nonzero address recorded as the new position owner.
/// @param margin The USDC collateral; must fit int128 for signed transfers.
/// @param perpDelta The signed perp amount; positive is long and negative is short.
/// @param amt1Limit The maximum USD amount paid or minimum USD amount received.
/// @param maxTotalFee The maximum total swap fee in USDC decimals.
/// @param deadline The latest accepted block timestamp in seconds.
struct OpenTakerParams {
    address holder;
    uint128 margin;
    int256 perpDelta;
    uint256 amt1Limit;
    uint256 maxTotalFee;
    uint64 deadline;
}
