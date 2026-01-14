// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Funding} from "../libraries/Funding.sol";
import {TimeWeightedAvg} from "../libraries/TimeWeightedAvg.sol";
import {UtilizationFee} from "../libraries/UtilizationFee.sol";
import {IFees} from "./modules/IFees.sol";
import {ILockupPeriod} from "./modules/ILockupPeriod.sol";
import {IMarginRatios} from "./modules/IMarginRatios.sol";
import {ISqrtPriceImpactLimit} from "./modules/ISqrtPriceImpactLimit.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

/// @title IPerpManager
/// @notice Interface for the PerpManager contract
/// TODO: add comments
interface IPerpManager {
    /* STRUCTS */

    struct PerpConfig {
        PoolKey key;
        address creator;
        address vault;
        address beacon;
        IFees fees;
        IMarginRatios marginRatios;
        ILockupPeriod lockupPeriod;
        ISqrtPriceImpactLimit sqrtPriceImpactLimit;
    }

    struct PerpState {
        TimeWeightedAvg.State twAvg;
        Funding.State funding;
        UtilizationFee.State utilization;
        uint256 cumlBadDebtX96;
        uint128 insurance;
        uint128 longOI;
        uint128 shortOI;
    }

    struct Position {
        PoolId perpId;
        uint256 margin;
        int256 entryPerpDelta;
        int256 entryUsdDelta;
        int256 entryCumlFundingX96;
        uint256 entryCumlBadDebtX96;
        uint256 entryCumlUtilizationX96;
        IMarginRatios.MarginRatios marginRatios;
        MakerDetails makerDetails;
    }

    struct MakerDetails {
        uint32 unlockTimestamp;
        int24 tickLower;
        int24 tickUpper;
        uint128 liquidity;
        int256 entryCumlFundingBelowX96;
        int256 entryCumlFundingWithinX96;
        int256 entryCumlFundingDivSqrtPWithinX96;
    }

    struct CreatePerpParams {
        address beacon;
        IFees fees;
        IMarginRatios marginRatios;
        ILockupPeriod lockupPeriod;
        ISqrtPriceImpactLimit sqrtPriceImpactLimit;
        uint160 startingSqrtPriceX96;
    }

    struct OpenMakerPositionParams {
        address holder;
        uint128 margin;
        uint120 liquidity;
        int24 tickLower;
        int24 tickUpper;
        uint128 maxAmt0In; // Maximum amount of token0 to send in
        uint128 maxAmt1In; // Maximum amount of token1 to send in
    }

    struct OpenTakerPositionParams {
        address holder;
        bool isLong;
        uint128 margin;
        uint24 marginRatio;
        uint128 unspecifiedAmountLimit; // min perps out if long; max perps in if short
    }

    struct AdjustNotionalParams {
        uint256 posId;
        int256 perpDelta;
        uint128 usdLimit;
    }

    struct AdjustMarginParams {
        uint256 posId;
        int256 marginDelta;
    }

    struct ClosePositionParams {
        uint256 posId;
        uint128 minAmt0Out; // Used for closing maker positions, otherwise ignored
        uint128 minAmt1Out; // Minimum usd to sell for if long, otherwise ignored
        uint128 maxAmt1In; // Maximum usd to buy for if short, otherwise ignored
    }

    /* EVENTS */

    event PerpCreated(PoolId perpId, address beacon, uint256 sqrtPriceX96, uint256 indexPriceX96);
    event PositionOpened(
        PoolId perpId,
        uint256 sqrtPriceX96,
        uint256 longOI,
        uint256 shortOI,
        uint256 posId,
        bool isMaker,
        int256 perpDelta,
        int256 usdDelta,
        int24 tickLower,
        int24 tickUpper
    );
    event NotionalAdjusted(
        PoolId perpId, uint256 sqrtPriceX96, uint256 longOI, uint256 shortOI, uint256 posId, int256 newPerpDelta
    );
    event MarginAdjusted(PoolId perpId, uint256 posId, uint256 newMargin);
    event PositionClosed(
        PoolId perpId,
        uint256 sqrtPriceX96,
        uint256 longOI,
        uint256 shortOI,
        uint256 posId,
        bool wasMaker,
        bool wasLiquidated,
        bool wasPartialClose,
        int256 perpDelta,
        int256 usdDelta,
        int24 tickLower,
        int24 tickUpper
    );
    event FeesModuleRegistered(IFees feesModule);
    event MarginRatiosModuleRegistered(IMarginRatios marginRatiosModule);
    event LockupPeriodModuleRegistered(ILockupPeriod lockupPeriodModule);
    event SqrtPriceImpactLimitModuleRegistered(ISqrtPriceImpactLimit sqrtPriceImpactLimitModule);

    /* ERRORS */

    error ZeroLiquidity();
    error ZeroNotional();
    error TicksOutOfBounds();
    error InvalidMargin();
    error InvalidMarginDelta();
    error InvalidCaller();
    error PositionLocked();
    error ZeroDelta();
    error InvalidMarginRatio();
    error FeesNotRegistered();
    error MarginRatiosNotRegistered();
    error LockupPeriodNotRegistered();
    error SqrtPriceImpactLimitNotRegistered();
    error FeeTooLarge();
    error MakerNotAllowed();
    error BeaconNotRegistered();
    error PerpDoesNotExist();
    error StartingSqrtPriceTooLow();
    error StartingSqrtPriceTooHigh();
    error CouldNotFullyFill();

    /* FUNCTIONS */

    function registerFeesModule(IFees feesModule) external;
    function registerMarginRatiosModule(IMarginRatios marginRatiosModule) external;
    function registerLockupPeriodModule(ILockupPeriod lockupPeriodModule) external;
    function registerSqrtPriceImpactLimitModule(ISqrtPriceImpactLimit sqrtPriceImpactLimitModule) external;

    function isFeesRegistered(IFees feesModule) external view returns (bool);
    function isMarginRatiosRegistered(IMarginRatios marginRatiosModule) external view returns (bool);
    function isLockupPeriodRegistered(ILockupPeriod lockupPeriodModule) external view returns (bool);
    function isSqrtPriceImpactLimitRegistered(ISqrtPriceImpactLimit sqrtPriceImpactLimitModule)
        external
        view
        returns (bool);

    function takerOpenInterest(PoolId perpId) external view returns (uint128 longOI, uint128 shortOI);
}
