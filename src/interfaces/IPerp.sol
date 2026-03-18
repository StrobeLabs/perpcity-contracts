// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";

interface IPerp {
    struct Position {
        BalanceDelta delta;
        int128 margin;
        uint24 liqMarginRatio;
        int256 lastCumlFundingX96;
    }

    struct MakerDetails {
        int24 tickLower;
        int24 tickUpper;
        int128 liquidity;
        MakerFunding lastCumlFunding;
    }

    struct TakerDetails {
        uint256 lastCumlBadDebtX96;
        uint256 lastCumlUtilFeesX96;
    }

    // / @return cumlFundingBelowX96 Cumulative funding if updates were only counted below the lower tick
    // / @return cumlFundingWithinX96 Cumulative funding if updates were only counted within the range
    // / @return cumlFundingDivSqrtPWithinX96 Cuml funding / sqrt price if updates were only counted within the range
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
        uint256 protocolFeeAmt;
    }

    struct FeeFund {
        uint128 insurance;
        uint128 uncollectedFees;
    }

    struct OpenInterest {
        uint128 long;
        uint128 short;
    }

    struct Rates {
        uint128 emaAmmPriceX96;
        uint128 emaIndexX96;
        int96 fundingPerDay; // in 1e18
        uint96 utilFeePerDay; // in 1e18
        uint64 lastTouch;
    }

    struct Cumulatives {
        uint256 badDebtX96;
        int256 fundingX96;
        int256 fundingDivSqrtPX96;
        uint256 utilFeesX96;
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
    event MakerConvertedToTaker();

    error ZeroDelta();
    error MinAmtUnmet();
    error MarginTooLow();
    error InvalidHolder();
    error MaxAmtExceeded();
    error NotionalTooLow(); // TODO: rename to posValue or something
    error NotPoolManager();
    error LiquidityTooLow();
    error NotLiquidatable();
    error TicksOutOfBounds();
    error MarginRatioTooLow();
    error PriceImpactTooHigh();
    error UnauthorizedCaller();
    error CallerNotFeeRecipient();
    error NegativePositionEquity();
    error InsufficientLiquidityToFill();
}
