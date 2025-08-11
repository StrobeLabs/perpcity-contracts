// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.26;

import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { FixedPoint96 } from "./FixedPoint96.sol";
import { Tick } from "./Tick.sol";
import { PoolId } from "@uniswap/v4-core/src/types/PoolId.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { AccountingToken } from "../AccountingToken.sol";
import { UniswapV4Utility } from "./UniswapV4Utility.sol";
import { Currency } from "@uniswap/v4-core/src/types/Currency.sol";
import { IHooks } from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { PerpVault } from "../PerpVault.sol";
import { TickTWAP } from "./TickTWAP.sol";
import { MAX_CARDINALITY } from "../utils/Constants.sol";
import { IPerpManager } from "../interfaces/IPerpManager.sol";
import { LPFeeLibrary } from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import { SafeCast } from "@uniswap/v4-core/src/libraries/SafeCast.sol";
import { MoreSignedMath } from "./MoreSignedMath.sol";
import { ITWAPBeacon } from "../interfaces/ITWAPBeacon.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

library Perp {
    using TickTWAP for TickTWAP.Observation[MAX_CARDINALITY];
    using Math for uint256;
    using SafeCast for *;

    struct State {
        address vault; // Address holding all usdc for the perp
        uint32 creationTimestamp; // Timestamp of perp creation
        uint32 makerLockupPeriod; // Time makers must wait before closing their position
        uint24 tradingFee; // Fee charged in usdc on opening taker positions in hundredths of bips
        address beacon; // Address of the beacon contract that gives index price
        uint32 fundingInterval; // Amount of time it takes to experience 1 premium worth of funding per position size
        uint32 twapWindow; // Duration over which the mark and index TWAPs are calculated
        uint32 lastTwPremiumsUpdate; // Timestamp of last twPremiumX96 & twPremiumDivBySqrtPriceX96 update
        address creator; // Address of the creator of the perp that receives a portion of the trading fee
        uint128 tradingFeeCreatorSplitX96; // Creator’s share of the trading fee (e.g., 0.05 = 5%)
        uint128 tradingFeeInsuranceSplitX96; // Share of the trading fee that goes towards insurance (e.g., 0.05 = 5%)
        int256 twPremiumX96; // Time-weighted cumulative funding premium (mark - index), scaled by Q96 & WAD
        int256 twPremiumDivBySqrtPriceX96; // Time-weighted cumulative (premium / sqrtPrice), scaled by Q96 & WAD
        int256 premiumPerSecondX96; // Current funding premium per second, scaled by Q96 and WAD
        uint256 nextTakerPosId; // ID of the next taker position opened
        uint128 priceImpactBandX96; // Maximum allowed divergence between mark and mark twap (e.g., 0.05 = 5%)
        uint128 maxOpeningLeverageX96; // Maximum leverage allowed when opening any position
        uint128 liquidationLeverageX96; // Leverage at which a position is considered liquidatable
        uint128 liquidationFeeX96; // Fee charged in usdc when a position is liquidated (e.g., 0.05 = 5%)
        uint128 liquidatorFeeSplitX96; // Share of liquidation fee that goes towards the liquidator (e.g., 0.05 = 5%)
        uint128 badDebt; // Amount of usd that has been lost without margin covering it (e.g., 100e18 = 100 usd)
        uint128 totalMargin; // Total margin in usd (e.g., 100e18 = 100 usd)
        uint128 marketDeathThresholdX96; // Threshold of market health when market death is allowed (e.g., 0.95 = 95%)
        PoolKey poolKey; // Uniswap's key for identifying a pool
        TickTWAP.State twapState; // Helpers for computing mark twap
        mapping(uint256 => IPerpManager.MakerState) makerPositions; // All open maker positions
        mapping(uint256 => IPerpManager.TakerState) takerPositions; // All open taker positions
        mapping(int24 => Tick.GrowthInfo) tickGrowthInfo; // Growth info for each tick, used to help compute funding
    }

    function createPerp(
        mapping(PoolId => State) storage perps,
        IPerpManager.Contracts memory contracts,
        IPerpManager.CreatePerpParams memory params
    )
        external
        returns (PoolId perpId)
    {
        validateParams(params);

        PoolKey memory poolKey = createUniswapPool(params.tickSpacing, params.startingSqrtPriceX96, contracts);
        perpId = poolKey.toId();

        // create a vault that will hold all usdc for the perp
        PerpVault vault = new PerpVault(address(this), contracts.usdc);

        // cast timestamp to 32 bits
        uint32 currentTimestamp = uint32(block.timestamp);

        // initialize perp state
        State storage perp = perps[perpId];

        perp.vault = address(vault);
        perp.creationTimestamp = currentTimestamp;
        perp.makerLockupPeriod = params.makerLockupPeriod;
        perp.tradingFee = params.tradingFee;
        perp.beacon = params.beacon;
        perp.fundingInterval = params.fundingInterval;
        perp.twapWindow = params.twapWindow;
        perp.creator = msg.sender;
        perp.tradingFeeCreatorSplitX96 = params.tradingFeeCreatorSplitX96;
        perp.tradingFeeInsuranceSplitX96 = params.tradingFeeInsuranceSplitX96;
        perp.nextTakerPosId = 1; // taker IDs start at 1
        perp.priceImpactBandX96 = params.priceImpactBandX96;
        perp.maxOpeningLeverageX96 = params.maxOpeningLeverageX96;
        perp.liquidationLeverageX96 = params.liquidationLeverageX96;
        perp.liquidationFeeX96 = params.liquidationFeeX96;
        perp.liquidatorFeeSplitX96 = params.liquidatorFeeSplitX96;
        perp.marketDeathThresholdX96 = params.marketDeathThresholdX96;
        perp.poolKey = poolKey;

        // initialize twap helpers, cardinalityNext will be set to 1 at first
        (perp.twapState.cardinality, perp.twapState.cardinalityNext) =
            perp.twapState.observations.initialize(currentTimestamp);

        // grow cardinalityNext to the desired initial CardinalityNext
        perp.twapState.cardinalityNext =
            perp.twapState.observations.grow(perp.twapState.cardinalityNext, params.initialCardinalityNext);

        // add the current tick as the first observation
        (perp.twapState.index, perp.twapState.cardinality) = perp.twapState.observations.write(
            perp.twapState.index,
            currentTimestamp,
            TickMath.getTickAtSqrtPrice(params.startingSqrtPriceX96),
            perp.twapState.cardinality,
            perp.twapState.cardinalityNext
        );

        emit IPerpManager.PerpCreated(perpId, params.beacon, params.startingSqrtPriceX96);
    }

    function validateParams(IPerpManager.CreatePerpParams memory params) internal pure {
        // Uniswap already validates pool creation parameters

        if (params.beacon == address(0)) revert IPerpManager.InvalidBeaconAddress(params.beacon);

        if (params.tradingFee > LPFeeLibrary.MAX_LP_FEE) revert IPerpManager.InvalidTradingFee(params.tradingFee);

        if (params.maxOpeningLeverageX96 == 0) revert IPerpManager.InvalidMaxOpeningLeverage(params.maxOpeningLeverageX96);

        if (params.tradingFeeInsuranceSplitX96 + params.tradingFeeCreatorSplitX96 > FixedPoint96.UINT_Q96) {
            revert IPerpManager.InvalidFeeSplits(params.tradingFeeInsuranceSplitX96, params.tradingFeeCreatorSplitX96);
        }

        if (params.liquidationLeverageX96 <= params.maxOpeningLeverageX96) {
            revert IPerpManager.InvalidLiquidationLeverage(params.liquidationLeverageX96, params.maxOpeningLeverageX96);
        }

        if (params.liquidationFeeX96 > FixedPoint96.UINT_Q96) {
            revert IPerpManager.InvalidLiquidationFee(params.liquidationFeeX96);
        }

        if (params.liquidatorFeeSplitX96 > FixedPoint96.UINT_Q96) {
            revert IPerpManager.InvalidLiquidatorFeeSplit(params.liquidatorFeeSplitX96);
        }
    }

    function createUniswapPool(
        int24 tickSpacing,
        uint160 startingSqrtPriceX96,
        IPerpManager.Contracts memory contracts
    )
        internal
        returns (PoolKey memory poolKey)
    {
        // create two accounting tokens for the perp
        IERC20 currency0 = new AccountingToken(type(uint128).max);
        IERC20 currency1 = new AccountingToken(type(uint128).max);

        // approve the router and position manager to transfer accounting tokens from this address
        UniswapV4Utility.approveRouterAndPositionManager(contracts, currency0, currency1);

        // assign the smaller token address to currency0 and the larger token address to currency1
        // such that currency0 can always represent usd and currency1 can always represent perp contracts
        if (currency0 > currency1) (currency0, currency1) = (currency1, currency0);

        // create the pool key with a zero fee since we use custom fee logic
        poolKey = PoolKey({
            currency0: Currency.wrap(address(currency0)),
            currency1: Currency.wrap(address(currency1)),
            fee: 0,
            tickSpacing: tickSpacing,
            hooks: IHooks(address(this))
        });

        // initialize the pool in Uniswap's PoolManager
        contracts.poolManager.initialize(poolKey, startingSqrtPriceX96);
    }

    function updateTwPremiums(State storage perp, uint160 sqrtPriceX96) internal {
        int256 timeSinceLastUpdate = (block.timestamp - perp.lastTwPremiumsUpdate).toInt256();

        perp.twPremiumX96 += perp.premiumPerSecondX96 * timeSinceLastUpdate;

        perp.twPremiumDivBySqrtPriceX96 += MoreSignedMath.mulDiv(
            perp.premiumPerSecondX96, timeSinceLastUpdate * FixedPoint96.INT_Q96, sqrtPriceX96
        );

        perp.lastTwPremiumsUpdate = uint32(block.timestamp);
    }

    // expects updateTwPremiums() to have been called before to account for time during old premiumPerSecondX96
    function updatePremiumPerSecond(State storage perp, uint160 sqrtPriceX96) internal {
        uint32 twapSecondsAgo = uint32(block.timestamp - perp.creationTimestamp);
        twapSecondsAgo = twapSecondsAgo > perp.twapWindow ? perp.twapWindow : twapSecondsAgo;

        uint256 markTwapX96 = getTWAP(perp, twapSecondsAgo, TickMath.getTickAtSqrtPrice(sqrtPriceX96));
        uint256 indexTwapX96 = ITWAPBeacon(perp.beacon).getTWAP(twapSecondsAgo);

        perp.premiumPerSecondX96 = ((int256(markTwapX96) - int256(indexTwapX96)) / perp.fundingInterval.toInt256());
    }

    function getTWAP(
        State storage perp,
        uint32 twapSecondsAgo,
        int24 currentTick
    )
        internal
        view
        returns (uint256 twapPrice)
    {
        if (twapSecondsAgo == 0) {
            return sqrtPriceX96ToPriceX96(TickMath.getSqrtPriceAtTick(currentTick));
        }

        uint32[] memory secondsAgos = new uint32[](2);
        secondsAgos[0] = twapSecondsAgo;
        secondsAgos[1] = 0;
        int56[] memory tickCumulatives = perp.twapState.observations.observe(
            uint32(block.timestamp), secondsAgos, currentTick, perp.twapState.index, perp.twapState.cardinality
        );
        int56 tickCumulativesDelta = tickCumulatives[1] - tickCumulatives[0];
        return sqrtPriceX96ToPriceX96(
            TickMath.getSqrtPriceAtTick(int24(tickCumulativesDelta / int56(uint56(twapSecondsAgo))))
        );
    }

    function increaseCardinalityNext(
        State storage perp,
        uint32 cardinalityNext
    )
        internal
        returns (uint32 cardinalityNextOld, uint32 cardinalityNextNew)
    {
        cardinalityNextOld = perp.twapState.cardinalityNext;
        cardinalityNextNew = perp.twapState.observations.grow(cardinalityNextOld, cardinalityNext);
        perp.twapState.cardinalityNext = cardinalityNextNew;
    }

    function sqrtPriceX96ToPriceX96(uint256 sqrtPriceX96) internal pure returns (uint256) {
        return sqrtPriceX96.mulDiv(sqrtPriceX96, FixedPoint96.UINT_Q96);
    }

    // function marketHealthX96(
    //     State storage perp,
    //     ExternalContracts.Contracts memory contracts
    // )
    //     internal
    //     view
    //     returns (uint256)
    // {
    //     uint256 badDebtScaled = perp.badDebt.scale18To6();
    //     uint256 vaultBalance = contracts.usdc.balanceOf(perp.vault);
    //     if (badDebtScaled >= vaultBalance) {
    //         return 0; // Market is completely insolvent
    //     }

    //     return Math.mulDiv(vaultBalance - badDebtScaled, FixedPoint96.UINT_Q96, perp.totalMargin);
    // }
}
