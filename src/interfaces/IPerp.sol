// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";

interface IPerp {
    struct Position {
        BalanceDelta delta;
        int128 margin;
        uint24 liqMarginRatio;
        uint24 backstopMarginRatio;
        int256 lastCumlFundingX96;
    }

    struct MakerDetails {
        int24 tickLower;
        int24 tickUpper;
        int128 liquidity;
        uint128 longSupport;
        uint128 shortSupport;
        uint256 lastLongUtilFeeEarningsX96;
        uint256 lastShortUtilFeeEarningsX96;
        MakerFunding lastCumlFunding;
    }

    struct TakerDetails {
        uint256 lastLongUtilFeePaymentsX96;
        uint256 lastShortUtilFeePaymentsX96;
    }

    struct MakerFunding {
        int256 belowX96;
        int256 withinX96;
        int256 divSqrtPriceWithinX96;
    }

    struct Snapshot {
        int24 tick;
        uint160 sqrtAmmPriceX96;
        uint256 ammPriceX96;
        uint256 indexX96;
        uint256 emaAmmPriceX96;
        uint256 emaIndexX96;
    }

    struct SwapResult {
        BalanceDelta delta;
        uint256 ammPriceX96;
        uint256 perpValue;
        int256 totalFeeAmt;
        uint256 externalFeeAmt;
        uint256 protocolFeeAmt;
    }

    struct FeeFund {
        uint128 insurance;
        uint128 uncollectedFees;
    }

    struct LossState {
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
        uint128 emaAmmPriceX96;
        uint128 emaIndexX96;
        int96 fundingPerDay; // scaled by 1e18
        uint96 longUtilFeePerDay; // scaled by 1e18
        uint96 shortUtilFeePerDay; // scaled by 1e18
        uint64 lastTouch;
    }

    struct Cumulatives {
        int256 fundingX96;
        int256 fundingDivSqrtPX96;
        uint256 longUtilFeePaymentsX96;
        uint256 shortUtilFeePaymentsX96;
        uint256 longUtilFeeEarningsX96;
        uint256 shortUtilFeeEarningsX96;
    }

    struct TickInfo {
        int256 cumlFundingOppX96;
        int256 cumlFundingDivSqrtPOppX96;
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
    error MaxAmtExceeded();
    error NotPoolManager();
    error LiquidityTooLow();
    error NotLiquidatable();
    error TicksOutOfBounds();
    error MarginRatioTooLow();
    error PriceImpactTooHigh();
    error UnauthorizedCaller();
    error PositionDoesNotExist();
    error PositionValueTooLow();
    error CallerNotFeeRecipient();
    error NegativePositionEquity();
    error NoSystemFunds();
    error InsufficientLiquidityToFill();
    error InsufficientLongCapacity();
    error InsufficientShortCapacity();
    error LongUtilizationExceeded();
    error ShortUtilizationExceeded();
}
