// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";
import {IFees} from "./modules/IFees.sol";
import {IFunding} from "./modules/IFunding.sol";
import {IPricing} from "./modules/IPricing.sol";
import {IMarginRatios} from "./modules/IMarginRatios.sol";
import {IPriceImpact} from "./modules/IPriceImpact.sol";

interface IPerp {
    struct Position {
        BalanceDelta delta;
        uint128 margin;
        uint24 liqMarginRatio;
        uint24 backstopMarginRatio;
        int256 lastCumlFundingX96;
    }

    struct MakerDetails {
        int24 tickLower;
        int24 tickUpper;
        uint128 liquidity;
        uint256 lastLongUtilEarningsX96;
        uint256 lastShortUtilEarningsX96;
        Capacity capacity;
        MakerFunding lastCumlFunding;
    }

    struct TakerDetails {
        uint256 lastLongUtilPaymentsX96;
        uint256 lastShortUtilPaymentsX96;
    }

    struct MakerFunding {
        int256 belowX96;
        int256 withinX96;
        int256 divSqrtPriceWithinX96;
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

    struct PricePair {
        uint128 ammPrice;
        uint128 index;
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

    struct Modules {
        IBeacon beacon;
        IFees fees;
        IFunding funding;
        IMarginRatios marginRatios;
        IPriceImpact priceImpact;
        IPricing pricing;
    }

    event MakerClosed();
    event MakerOpened();
    event TakerClosed();
    event TakerOpened();
    event MakerAdjusted();
    event TakerAdjusted();
    event MakerLiquidated();
    event TakerLiquidated();
    event MakerBackstopped();
    event TakerBackstopped();
    event MakerConvertedToTaker();

    error ZeroDelta();

    error MinAmtUnmet();
    error MarginTooLow();
    error InvalidHolder();
    error NoSystemFunds();
    error ZeroLiquidity();
    error MaxAmtExceeded();
    error NegativeEquity();
    error NegativeMargin();
    error NotPoolManager();
    error NotLiquidatable();
    error NonMakerPosition();
    error NonTakerPosition();
    error TicksOutOfBounds();
    error MarginRatioTooLow();
    error PriceImpactTooHigh();
    error UnauthorizedCaller();
    error PositionValueTooLow();
    error PositionDoesNotExist();
    error NegativePositionEquity();
    error LongUtilizationExceeded();
    error InsufficientLongCapacity();
    error ShortUtilizationExceeded();
    error InsufficientShortCapacity();
    error InsufficientLiquidityToFill();

}
