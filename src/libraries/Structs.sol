// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IFees} from "../interfaces/modules/IFees.sol";
import {IFunding} from "../interfaces/modules/IFunding.sol";
import {IPricing} from "../interfaces/modules/IPricing.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";
import {IPriceImpact} from "../interfaces/modules/IPriceImpact.sol";
import {IMarginRatios} from "../interfaces/modules/IMarginRatios.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";

/// @dev Shared protocol structs.
///
/// Units:
/// - Prices are scaled by 2^96.
/// - Margin, USD deltas, and fees use USDC decimals.
/// - Fee and margin-ratio parameters are scaled by 1e6.
/// - Funding and utilization rates are scaled by 1e18 per day.
///
/// BalanceDelta sign convention:
/// - amount0 is the perp balance.
/// - amount1 is the USD balance.
/// - Positive values are assets held by the position.
/// - Negative values are debts owed by the position.

/* CONFIGURATION AND CONTEXT */

/// @dev Trusted module set that parameterizes market behavior.
struct Modules {
    IBeacon beacon;
    IFees fees;
    IFunding funding;
    IMarginRatios marginRatios;
    IPriceImpact priceImpact;
    IPricing pricing;
}

/// @dev Module set plus immutable and cached market context passed into PerpLogic.
struct Env {
    Modules modules;
    PoolId poolId;
    uint256 emaWindow;
    uint256 protocolFee;
}

/* ROOT STORAGE */

/// @dev Persistent state for one perp market. Stored once in Perp and passed by storage pointer into PerpLogic.
struct PerpStorage {
    mapping(uint256 => Position) positions;
    mapping(uint256 => Maker) makers;
    mapping(uint256 => Taker) takers;
    mapping(int24 => TickInfo) ticks;
    FeeFund feeFund;
    SolvencyState solvencyState;
    OpenInterest oi;
    Capacity cap;
    PricePair emas;
    Cumulatives cumls;
    Rates rates;
}

/* POSITION STATE */

/// @dev Base position state shared by makers and takers.
struct Position {
    /// @dev Signed perp and USD inventory or debt.
    BalanceDelta delta;
    /// @dev Settled collateral backing the position.
    uint128 margin;
    /// @dev Liquidation threshold scaled by 1e6.
    uint24 liqMarginRatio;
    /// @dev Backstop threshold scaled by 1e6.
    uint24 backstopMarginRatio;
    /// @dev Funding checkpoint for base perp exposure.
    int256 lastCumlFundingX96;
}

/// @dev Maker-specific state for an active liquidity range.
struct Maker {
    int24 tickLower;
    int24 tickUpper;
    uint128 liquidity;
    uint256 lastLongUtilEarningsX96;
    uint256 lastShortUtilEarningsX96;
    /// @dev Long and short taker open interest this maker can support.
    Capacity capacity;
    /// @dev Funding checkpoints for range-based maker exposure.
    MakerFunding lastCumlFunding;
}

/// @dev Taker-specific checkpoints for utilization fees.
struct Taker {
    uint256 lastLongUtilPaymentsX96;
    uint256 lastShortUtilPaymentsX96;
}

/* AGGREGATE MARKET STATE */

/// @dev Current taker open interest by side.
struct OpenInterest {
    uint128 long;
    uint128 short;
}

/// @dev Available long and short taker open-interest capacity supplied by makers.
struct Capacity {
    uint128 long;
    uint128 short;
}

/// @dev Accrued protocol-owned and market-owned fee balances.
struct FeeFund {
    uint80 insurance;
    uint80 creatorFees;
    uint80 protocolFees;
}

/// @dev Market-level solvency state used for bad debt socialization.
struct SolvencyState {
    uint128 badDebt;
    uint128 totalMargin;
}

/* ORACLE, RATE, AND CUMULATIVE ACCOUNTING */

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
}

/// @dev Global cumulative values used to settle funding and utilization fees.
struct Cumulatives {
    int256 fundingX96;
    int256 fundingDivSqrtPX96;
    uint256 longUtilPaymentsX96;
    uint256 shortUtilPaymentsX96;
    uint256 longUtilEarningsX96;
    uint256 shortUtilEarningsX96;
}

/// @dev Per-tick funding state used to calculate maker funding inside a liquidity range.
struct TickInfo {
    int256 cumlFundingOppX96;
    int256 cumlFundingDivSqrtPOppX96;
}

/// @dev Cumulative funding values needed to settle maker range exposure.
struct MakerFunding {
    int256 belowX96;
    int256 withinX96;
    int256 divSqrtPriceWithinX96;
}

/* TEMPORARY EXECUTION DATA */

/// @dev Accrued market snapshot reused during one state transition.
struct Snapshot {
    int24 tick;
    uint160 sqrtAmmPrice;
    PricePair spots;
    PricePair emas;
    uint256 markPrice;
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
}

/// @dev Settled maker time fees. Positive total is subtracted from margin; negative total credits margin.
struct MakerTimeFees {
    int256 total;
    int256 funding;
    uint256 longUtil;
    uint256 shortUtil;
}

/* SETTLED PREVIEW VIEWS */

/// @dev Read-only settled snapshot of a maker position, computed as if funding, utilization, and LP fees were settled
/// at the current block. `margin` is the settled collateral (starting margin plus pending LP fees, minus net pending
/// time fees). `value` and `pnl` are evaluated at the current mark price, `equity` is `margin + pnl`, and `healthy`
/// reflects the liquidation-threshold check the write paths apply. Mirrors the accounting in `PerpLogic.adjustMaker`.
struct MakerPreview {
    uint256 margin;
    int256 pendingFunding;
    uint256 pendingLongUtil;
    uint256 pendingShortUtil;
    uint256 pendingLpFees;
    uint256 value;
    int256 pnl;
    int256 equity;
    bool healthy;
}

/// @dev Read-only settled snapshot of a taker position, computed as if funding and utilization were settled at the
/// current block. `margin` is the settled collateral, `value` and `pnl` are evaluated at the current mark price,
/// `equity` is `margin + pnl`, and `healthy` reflects the liquidation-threshold check. Mirrors `PerpLogic.adjustTaker`.
struct TakerPreview {
    uint256 margin;
    int256 pendingFunding;
    uint256 pendingUtil;
    uint256 value;
    int256 pnl;
    int256 equity;
    bool healthy;
}

/* EXTERNAL ACTION PARAMETERS */

/// @dev Opens maker liquidity. maxAmt* are maximum amounts of underlying accounting tokens to deposit or borrow.
struct OpenMakerParams {
    address holder;
    uint128 margin;
    int24 tickLower;
    int24 tickUpper;
    uint128 liquidity;
    uint256 maxAmt0In;
    uint256 maxAmt1In;
}

/// @dev Adjusts maker margin and liquidity. For removals, amt*Limit are min or max amounts of underlying accounting
/// tokens to receive or pay.
struct AdjustMakerParams {
    uint256 posId;
    int128 marginDelta;
    int128 liquidityDelta;
    uint256 amt0Limit;
    uint256 amt1Limit;
}

/// @dev Opens taker exposure. amt1Limit is max or min USD to pay or receive for buys or sells.
struct OpenTakerParams {
    address holder;
    uint128 margin;
    int256 perpDelta;
    uint256 amt1Limit;
}

/// @dev Adjusts taker margin and exposure. amt1Limit is max or min USD to pay or receive for buys or sells.
struct AdjustTakerParams {
    uint256 posId;
    int128 marginDelta;
    int256 perpDelta;
    uint256 amt1Limit;
}
