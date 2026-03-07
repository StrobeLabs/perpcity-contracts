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
        uint128 liquidity;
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

    error CallerNotFeeController();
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
    /// @notice Thrown when the caller is not the pool manager
    error NotPoolManager();
    /// @notice Thrown when an invalid action number is provided
    error InvalidAction(uint8 action);
    /// @notice Thrown when the amount sent in is greater than the maximum amount specified
    error MaximumAmountExceeded();
    /// @notice Thrown when the amount received is less than the minimum amount specified
    error MinimumAmountInsufficient();
}
