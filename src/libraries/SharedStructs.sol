// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";
import {IFees} from "../interfaces/modules/IFees.sol";
import {IFunding} from "../interfaces/modules/IFunding.sol";
import {IMarginRatios} from "../interfaces/modules/IMarginRatios.sol";
import {IPriceImpact} from "../interfaces/modules/IPriceImpact.sol";
import {IPricing} from "../interfaces/modules/IPricing.sol";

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

struct Env {
    Modules modules;
    PoolId poolId;
    uint256 emaWindow;
    uint256 protocolFee;
}

struct Modules {
    IBeacon beacon;
    IFees fees;
    IFunding funding;
    IMarginRatios marginRatios;
    IPriceImpact priceImpact;
    IPricing pricing;
}

struct PricePair {
    uint128 ammPrice;
    uint128 index;
}

struct Position {
    BalanceDelta delta;
    uint128 margin;
    uint24 liqMarginRatio;
    uint24 backstopMarginRatio;
    int256 lastCumlFundingX96;
}

struct Maker {
    int24 tickLower;
    int24 tickUpper;
    uint128 liquidity;
    uint256 lastLongUtilEarningsX96;
    uint256 lastShortUtilEarningsX96;
    Capacity capacity;
    MakerFunding lastCumlFunding;
}

struct Taker {
    uint256 lastLongUtilPaymentsX96;
    uint256 lastShortUtilPaymentsX96;
}

struct MakerFunding {
    int256 belowX96;
    int256 withinX96;
    int256 divSqrtPriceWithinX96;
}

struct MakerTimeFees {
    int256 total;
    int256 funding;
    uint256 longUtil;
    uint256 shortUtil;
}

struct Snapshot {
    int24 tick;
    uint160 sqrtAmmPrice;
    PricePair spots;
    PricePair emas;
    uint256 markPrice;
}

struct SwapResult {
    BalanceDelta delta;
    uint256 ammPrice;
    int256 totalFeeAmt;
    uint256 lpFeeAmt;
    uint256 protocolFeeAmt;
    uint256 creatorFeeAmt;
    uint256 insuranceFeeAmt;
}

struct FeeFund {
    uint80 insurance;
    uint80 creatorFees;
    uint80 protocolFees;
}

struct SolvencyState {
    uint128 badDebt;
    uint128 totalMargin;
}

struct OpenInterest {
    uint128 long;
    uint128 short;
}

struct Capacity {
    uint128 long;
    uint128 short;
}

struct Rates {
    int88 fundingPerDay; // scaled by 1e18
    uint64 longUtilFeePerDay; // scaled by 1e18
    uint64 shortUtilFeePerDay; // scaled by 1e18
    uint40 lastTouch;
}

struct Cumulatives {
    int256 fundingX96;
    int256 fundingDivSqrtPX96;
    uint256 longUtilPaymentsX96;
    uint256 shortUtilPaymentsX96;
    uint256 longUtilEarningsX96;
    uint256 shortUtilEarningsX96;
}

struct TickInfo {
    int256 cumlFundingOppX96;
    int256 cumlFundingDivSqrtPOppX96;
}

struct OpenMakerParams {
    address holder;
    uint128 margin;
    int24 tickLower;
    int24 tickUpper;
    uint128 liquidity;
    uint256 maxAmt0In;
    uint256 maxAmt1In;
}

struct AdjustMakerParams {
    uint256 posId;
    int128 marginDelta;
    int128 liquidityDelta;
    uint256 amt0Limit;
    uint256 amt1Limit;
}

struct OpenTakerParams {
    address holder;
    uint128 margin;
    int256 perpDelta;
    uint256 amt1Limit;
}

struct AdjustTakerParams {
    uint256 posId;
    int128 marginDelta;
    int256 perpDelta;
    uint256 amt1Limit;
}
