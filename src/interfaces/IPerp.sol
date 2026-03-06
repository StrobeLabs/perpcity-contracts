// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

interface IPerp {
    // TODO pack structs
    struct Position {
        uint256 margin;
        int256 perpDelta;
        int256 usdDelta;
        int256 lastCumlFundingX96;
        uint24 liqMarginRatio;
    }

    struct MakerDetails {
        int24 tickLower;
        int24 tickUpper;
        int256 lastCumlFundingBelowX96;
        int256 lastCumlFundingWithinX96;
        int256 lastCumlFundingDivSqrtPWithinX96;
    }

    struct TakerDetails {
        uint256 lastCumlBadDebtX96;
        uint256 lastCumlUtilizationX96;
    }

    event MakerOpened();
    event TakerOpened();
    event MakerClosed();
    event TakerClosed();
    event TakerAdjusted();
    event TakerLiquidated();
    event MakerConvertedToTaker();
    event MakerLiquidated();

    error CallerNotFeeRecipient();
    error MarginTooLow();
    error LiquidityTooLow();
    error TicksOutOfBounds();
    error ZeroDelta();
    error NotionalTooLow();
    error MarginRatioTooLow();
    error InsufficientLiquidityToFill();
    error PriceImpactTooHigh();
    error UnauthorizedCaller();
    error NegativePositionEquity();
    error NotLiquidatable();
}
