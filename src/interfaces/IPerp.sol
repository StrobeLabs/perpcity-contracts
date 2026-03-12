// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";

interface IPerp {
    struct Position {
        BalanceDelta delta;
        uint128 margin;
        uint24 liqMarginRatio;
        int256 lastCumlFundingX96;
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
        uint256 lastCumlUtilFeesX96;
    }

    struct Snapshot {
        int24 tick;
        uint160 sqrtMarkX96;
        uint256 markX96;
        uint256 indexX96;
        uint256 emaMarkX96;
        uint256 emaIndexX96;
    }

    struct SwapResult {
        BalanceDelta delta;
        uint256 markX96;
        uint256 perpValue;
        uint256 totalFeeAmt;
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
        uint128 emaIndexX96;
        uint128 emaMarkX96;
        int96 fundingPerDay; // in 1e18
        uint96 utilFeePerDay; // in 1e18
        uint64 lastTouch;
    }

    event MakerOpened();
    event TakerOpened();
    event MakerClosed();
    event TakerClosed();
    event TakerAdjusted();
    event TakerLiquidated();
    event MakerConvertedToTaker();
    event MakerLiquidated();

    error InvalidHolder();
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
    /// @notice Thrown when the amount sent in is greater than the maximum amount specified
    error MaximumAmountExceeded();
    /// @notice Thrown when the amount received is less than the minimum amount specified
    error MinimumAmountInsufficient();

    /// @notice State that must be stored by contracts using this library
    /// @param lastCumlFundingUpdate The timestamp of the last update to cumlFundingX96 & cumlFundingDivSqrtPX96
    /// @param fundingPerSecondX96 The funding owed per position size per second, scaled by 2^96. If positive, it means
    /// that longs pay shorts. If negative, it means that shorts pay longs
    /// @param cumlFundingX96 Cumulative funding per position size since market creation. i.e. This is the amount that a
    /// size 1 perp long position would pay in funding if opened at market creation. Σ(fundingPerSecondX96 * Δt)
    /// @param cumlFundingDivSqrtPX96 Cumulative funding divided by sqrt mark price since market creation. It is similar
    /// to cumlFundingX96 but divided by sqrt price at the time of update. Σ(fundingPerSecondX96 * Δt / sqrtPriceX96)
    /// @param ticks A mapping of ticks which mimicks the perp's corresponding Uniswap pool's ticks but instead holds
    /// information that helps calculate cumulative funding between certain tick ranges

    /// @notice Information about a tick that helps calculate cumulative funding between certain tick ranges
    /// @dev We assume all cumulative funding updates before a tick was initialized happened below it. For example,
    /// if tick 0 was initialized when global state.cumlFundingX96 was 100, then we assume cumlFundingX96 grew
    // from 0 to 100 below tick 0.
    /// @param cumlFundingOppX96 Cumulative funding if only updates on the opposite side of a tick were counted. For
    /// example, if this is tick 0 and the current tick is 100, then it represents cumulative funding below tick 0. If
    /// current tick was -100, then it represents cumulative funding above tick 0. Cumulative funding on the same side
    /// as the current tick can be calculated with state.cumlFundingX96 - cumlFundingOppX96
    /// @param cumlFundingDivSqrtPOppX96 Cumulative funding divided by sqrt price if only updates on the opposite side
    /// of a tick were counted. For example, if this is tick 0 and the current tick is 100, then it represents
    /// cumlFundingDivSqrtP below tick 0. If current tick was -100, then it represents cumlFundingDivSqrtP above tick 0.
    /// cumlFundingDivSqrtP on the same side as the current tick can be calculated with
    /// state.cumlFundingDivSqrtPX96 - cumlFundingDivSqrtPOppX96
    struct TickInfo {
        int256 cumlFundingOppX96;
        int256 cumlFundingDivSqrtPOppX96;
    }

    
}
