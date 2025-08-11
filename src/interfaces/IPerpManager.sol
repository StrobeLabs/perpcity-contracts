// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.26;

import { PoolId } from "@uniswap/v4-core/src/types/PoolId.sol";
import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import { IUniversalRouter } from "@uniswap/universal-router/contracts/interfaces/IUniversalRouter.sol";
import { IPositionManager } from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import { IPermit2 } from "@uniswap/permit2/src/interfaces/IPermit2.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

interface IPerpManager {
    struct Contracts {
        IPoolManager poolManager;
        IUniversalRouter router;
        IPositionManager positionManager;
        IPermit2 permit2;
        IERC20 usdc;
        address creationFeeRecipient;
    }

    struct MakerState {
        address holder; // Address of the maker
        uint32 entryTimestamp; // Timestamp of when the maker opened their position
        int24 tickLower; // Lower tick of the maker's position
        int24 tickUpper; // Upper tick of the maker's position
        uint128 margin; // Margin in usdc (e.g., 100e6 = 100 usdc)
        uint128 liquidity; // Liquidity in Uniswap liquidity units
        uint128 perpsBorrowed; // Amount of perp accounting tokens borrowed as liquidity in WAD (e.g., 2e18 = 2 perps)
        uint128 usdBorrowed; // Amount of usd accounting tokens borrowed as liquidity in WAD (e.g., 100e10 = 100 usd)
        int256 entryTwPremiumX96; // twPremiumX96 at the time of entry
        int256 entryTwPremiumDivBySqrtPriceX96; // twPremiumDivBySqrtPriceX96 at the time of entry
    }

    struct TakerState {
        address holder; // Address of the taker
        bool isLong; // Whether the taker is long or short
        uint128 size; // Size of the taker's position in WAD (e.g., 1e18 = 1 perp contracts)
        uint128 margin; // Margin in usdc (e.g., 100e6 = 100 usdc)
        uint128 entryValue; // Usd value of the taker's position at the time of entry in WAD (e.g., 100e18 = 100 usd)
        int256 entryTwPremiumX96; // twPremiumX96 at the time of entry
    }

    struct CreatePerpParams {
        uint160 startingSqrtPriceX96; // Initial sqrt price for the perp's Uniswap pool
        uint32 initialCardinalityNext; // Initial number of observations that can be stored for computing mark twap
        uint32 makerLockupPeriod; // Time makers must wait before closing their position
        uint32 fundingInterval; // Amount of time it takes to experience 1 premium worth of funding per position size
        address beacon; // Address of the beacon contract that gives index price
        int24 tickSpacing; // Tick spacing for the perp's Uniswap pool
        uint24 tradingFee; // Fee charged in usdc on opening taker positions in hundredths of bips
        uint32 twapWindow; // Duration over which the mark and index TWAPs are calculated
        uint128 tradingFeeCreatorSplitX96; // Creator’s share of the trading fee (e.g., 0.05 = 5%)
        uint128 tradingFeeInsuranceSplitX96; // Share of the trading fee that goes towards insurance (e.g., 0.05 = 5%)
        uint128 priceImpactBandX96; // Maximum allowed divergence between mark and mark twap (e.g., 0.05 = 5%)
        uint128 maxOpeningLeverageX96; // Maximum leverage allowed when opening any position
        uint128 liquidationLeverageX96; // Leverage at which a position is considered liquidatable
        uint128 liquidationFeeX96; // Fee charged in usdc when a position is liquidated (e.g., 0.05 = 5%)
        uint128 liquidatorFeeSplitX96; // Share of liquidation fee that goes towards the liquidator (e.g., 0.05 = 5%)
        uint128 marketDeathThresholdX96; // Market health threshold for when market death is allowed (e.g., 0.95 = 95%)
    }

    struct OpenMakerPositionParams {
        uint128 margin; // Margin in usdc (e.g., 100e6 = 100 usdc)
        uint128 liquidity; // Liquidity in Uniswap liquidity units
        int24 tickLower; // Lower tick of the maker's position
        int24 tickUpper; // Upper tick of the maker's position
        uint128 maxAmount0In; // Maximum amount of token0 to send in
        uint128 maxAmount1In; // Maximum amount of token1 to send in
        uint256 expiryWindow; // Timeframe of validity after which execution will revert
    }

    struct OpenTakerPositionParams {
        bool isLong; // Whether the taker is long or short
        uint128 margin; // Margin in usdc (e.g., 100e6 = 100 usdc)
        uint256 leverageX96; // Leverage to open the position at
        uint128 minAmount0Out; // Minimum amount of perp contracts to receive if long, otherwise ignored
        uint128 maxAmount0In; // Maximum amount of perp contracts to borrow and sell if short, otherwise ignored
        uint256 expiryWindow; // Timeframe of validity after which execution will revert
    }

    struct AddMarginParams {
        uint256 posId; // ID of the maker or taker position
        uint128 margin; // Amount of usdc to add as margin (e.g., 100e6 = 100 usdc)
    }

    struct ClosePositionParams {
        uint256 posId; // ID of the maker or taker position
        uint128 minAmount1Out; // Minimum usd to sell for if long, otherwise ignored
        uint128 maxAmount1In; // Maximum usd to buy for if short, otherwise ignored
        uint256 expiryWindow; // Timeframe of validity after which execution will revert
    }

    // event PerpCreated(PoolId perpId, address beacon, uint256 markPriceX96);
    event MakerPositionOpened(PoolId perpId, uint256 makerPosId, MakerState makerPos, uint256 markPriceX96);
    event MakerMarginAdded(PoolId perpId, uint256 makerPosId, uint128 amount);
    event TakerPositionOpened(PoolId perpId, uint256 takerPosId, TakerState takerPos, uint256 markPriceX96);
    event MakerPositionClosed(
        PoolId perpId, uint256 makerPosId, bool wasLiquidated, MakerState makerPos, uint256 markPriceX96
    );
    event TakerPositionClosed(
        PoolId perpId, uint256 takerPosId, bool wasLiquidated, TakerState takerPos, uint256 markPriceX96
    );
    event TakerMarginAdded(PoolId perpId, uint256 takerPosId, uint128 amount);

    // error OpeningMarginOutOfBounds(uint128 margin, uint128 minMargin, uint128 maxMargin);
    // error OpeningLeverageOutOfBounds(uint256 leverageX96, uint128 minLeverageX96, uint128 maxLeverageX96);
    error InvalidClose(address caller, address holder, bool isLiquidated);
    error InvalidLiquidity(uint128 liquidity);
    error InvalidMargin(uint128 margin);
    error InvalidLeverage(uint256 leverageX96, uint128 maxOpeningLeverageX96);
    error InvalidCaller(address caller, address expectedCaller);
    // error InvalidFeeSplits(uint256 tradingFeeInsuranceSplitX96, uint256 tradingFeeCreatorSplitX96);
    error MakerPositionLocked(uint256 currentTimestamp, uint256 lockupPeriodEnd);
    // error MarketNotKillable();
    error InvalidPeriphery(address periphery, address expectedRouter, address expectedPositionManager);
    error PriceImpactTooHigh(uint256 priceX96, uint256 minPriceX96, uint256 maxPriceX96);

    event PerpCreated(PoolId perpId, address beacon, uint256 startingSqrtPriceX96);

    error InvalidBeaconAddress(address beacon);
    error InvalidTradingFee(uint24 tradingFee);
    error InvalidFeeSplits(uint256 tradingFeeInsuranceSplitX96, uint256 tradingFeeCreatorSplitX96);
    error InvalidMaxOpeningLeverage(uint128 maxOpeningLeverageX96);
    error InvalidLiquidationLeverage(uint128 liquidationLeverageX96, uint128 maxOpeningLeverageX96);
    error InvalidLiquidationFee(uint128 liquidationFeeX96);
    error InvalidLiquidatorFeeSplit(uint128 liquidatorFeeSplitX96);
}
