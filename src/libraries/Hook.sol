// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.26;

import { Hooks } from "@uniswap/v4-core/src/libraries/Hooks.sol";
import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import { SwapParams, ModifyLiquidityParams } from "@uniswap/v4-core/src/types/PoolOperation.sol";
import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { PoolId } from "@uniswap/v4-core/src/types/PoolId.sol";
import { BalanceDelta, BalanceDeltaLibrary } from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {
    BeforeSwapDelta, BeforeSwapDeltaLibrary, toBeforeSwapDelta
} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import { LPFeeLibrary } from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import { FullMath } from "@uniswap/v4-core/src/libraries/FullMath.sol";
import { SafeCast } from "@uniswap/v4-core/src/libraries/SafeCast.sol";
import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import { BaseHook } from "@uniswap/v4-periphery/src/utils/BaseHook.sol";
import { IMsgSender } from "@uniswap/v4-periphery/src/interfaces/IMsgSender.sol";
import { Tick } from "../libraries/Tick.sol";
import { Perp } from "../libraries/Perp.sol";
import { UniswapV4Utility } from "../libraries/UniswapV4Utility.sol";
import { LivePositionDetailsReverter } from "../libraries/LivePositionDetailsReverter.sol";
import { FixedPoint96 } from "../libraries/FixedPoint96.sol";
import { TokenMath } from "../libraries/TokenMath.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { TickTWAP } from "../libraries/TickTWAP.sol";
import { MAX_CARDINALITY } from "../utils/Constants.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { MakerActions } from "../libraries/MakerActions.sol";
import { IPerpManager } from "../interfaces/IPerpManager.sol";
import { TakerActions } from "../libraries/TakerActions.sol";

library Hook {
    using Perp for *;
    using Tick for mapping(int24 => Tick.GrowthInfo);
    using UniswapV4Utility for IPoolManager;
    using StateLibrary for IPoolManager;
    using LivePositionDetailsReverter for *;
    using TokenMath for uint256;
    using SafeERC20 for IERC20;
    using TickTWAP for TickTWAP.Observation[MAX_CARDINALITY];
    using FullMath for uint256;
    using MakerActions for Perp.State;
    using TakerActions for Perp.State;

    // ensures sender hook param is 
    modifier validateCaller(IPerpManager.Contracts memory contracts, address hookSender) {
        if (hookSender != address(contracts.router) && hookSender != address(contracts.positionManager))
        {
            revert IPerpManager.InvalidPeriphery(
                hookSender, address(contracts.router), address(contracts.positionManager)
            );
        }

        address msgSender = IMsgSender(hookSender).msgSender();
        if (msgSender != address(this)) revert IPerpManager.InvalidCaller(msgSender, address(this));
        _;
    }

    function beforeAddLiquidity(
        Perp.State storage perp,
        IPerpManager.Contracts memory contracts,
        address sender,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params
    )
        internal
        validateCaller(contracts, sender)
        returns (bytes4)
    {
        PoolId poolId = key.toId();

        bool isTickLowerInitializedBefore = contracts.poolManager.isTickInitialized(poolId, params.tickLower);
        bool isTickUpperInitializedBefore = contracts.poolManager.isTickInitialized(poolId, params.tickUpper);

        (uint160 sqrtPriceX96, int24 currentTick) = contracts.poolManager.getSqrtPriceX96AndTick(poolId);

        perp.updateTwPremiums(sqrtPriceX96);

        if (!isTickLowerInitializedBefore) {
            perp.tickGrowthInfo.initialize(
                params.tickLower, currentTick, perp.twPremiumX96, perp.twPremiumDivBySqrtPriceX96
            );
        }
        if (!isTickUpperInitializedBefore) {
            perp.tickGrowthInfo.initialize(
                params.tickUpper, currentTick, perp.twPremiumX96, perp.twPremiumDivBySqrtPriceX96
            );
        }

        return BaseHook.beforeAddLiquidity.selector;
    }

    function afterAddLiquidity(
        Perp.State storage perp,
        IPerpManager.Contracts memory contracts,
        PoolKey calldata key
    )
        internal
        returns (bytes4, BalanceDelta)
    {
        PoolId poolId = key.toId();

        (uint160 sqrtPriceX96,,,) = contracts.poolManager.getSlot0(poolId);

        perp.updatePremiumPerSecond(sqrtPriceX96);

        return (BaseHook.afterAddLiquidity.selector, BalanceDeltaLibrary.ZERO_DELTA);
    }

    function beforeRemoveLiquidity(
        Perp.State storage perp,
        IPerpManager.Contracts memory contracts,
        PoolKey calldata key
    )
        internal
        returns (bytes4)
    {
        PoolId poolId = key.toId();

        (uint160 sqrtPriceX96,,,) = contracts.poolManager.getSlot0(poolId);

        perp.updateTwPremiums(sqrtPriceX96);

        return BaseHook.beforeRemoveLiquidity.selector;
    }

    function afterRemoveLiquidity(
        Perp.State storage perp,
        IPerpManager.Contracts memory contracts,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params
    )
        internal
        returns (bytes4, BalanceDelta)
    {
        PoolId poolId = key.toId();

        bool isTickLowerInitializedAfter = contracts.poolManager.isTickInitialized(poolId, params.tickLower);
        bool isTickUpperInitializedAfter = contracts.poolManager.isTickInitialized(poolId, params.tickUpper);

        if (!isTickLowerInitializedAfter) {
            perp.tickGrowthInfo.clear(params.tickLower);
        }
        if (!isTickUpperInitializedAfter) {
            perp.tickGrowthInfo.clear(params.tickUpper);
        }

        return (BaseHook.afterRemoveLiquidity.selector, BalanceDeltaLibrary.ZERO_DELTA);
    }

    // only set non-zero fee if the swap is for opening a position
    function beforeSwap(
        Perp.State storage perp,
        IPerpManager.Contracts memory contracts,
        address sender,
        PoolKey calldata key,
        SwapParams calldata params,
        bytes calldata hookData
    )
        internal
        validateCaller(contracts, sender)
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        PoolId poolId = key.toId();
        (uint160 sqrtPriceX96, int24 startingTick) = contracts.poolManager.getSqrtPriceX96AndTick(poolId);

        perp.updateTwPremiums(sqrtPriceX96);

        assembly {
            tstore(poolId, startingTick)
        }

        uint24 fee = abi.decode(hookData, (uint24));
        if (fee == 0) {
            return (BaseHook.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
        }

        uint256 absAmountSpecified =
            params.amountSpecified < 0 ? uint256(-params.amountSpecified) : uint256(params.amountSpecified);
        uint256 feeAmount = FullMath.mulDiv(absAmountSpecified, fee, LPFeeLibrary.MAX_LP_FEE);

        uint256 creatorFeeAmount =
            FullMath.mulDiv(feeAmount, perp.tradingFeeCreatorSplitX96, FixedPoint96.UINT_Q96);
        contracts.poolManager.mint(address(this), key.currency1.toId(), creatorFeeAmount);
        contracts.usdc.safeTransferFrom(
            perp.vault, perp.creator, creatorFeeAmount.scale18To6()
        );

        uint256 insuranceFeeAmount =
            FullMath.mulDiv(feeAmount, perp.tradingFeeInsuranceSplitX96, FixedPoint96.UINT_Q96);
        contracts.poolManager.mint(address(this), key.currency1.toId(), insuranceFeeAmount);

        uint256 lpFeeAmount = feeAmount - creatorFeeAmount - insuranceFeeAmount;
        contracts.poolManager.donate(key, 0, lpFeeAmount, bytes(""));

        return (BaseHook.beforeSwap.selector, toBeforeSwapDelta(SafeCast.toInt128(feeAmount), 0), 0);
    }

    function afterSwap(
        Perp.State storage perp,
        IPerpManager.Contracts memory contracts,
        PoolKey calldata key
    )
        internal
        returns (bytes4, int128)
    {
        PoolId poolId = key.toId();

        int24 startingTick;
        assembly {
            startingTick := tload(poolId)
        }

        (uint160 sqrtPriceX96, int24 endingTick) = contracts.poolManager.getSqrtPriceX96AndTick(poolId);
        uint256 priceX96 = Perp.sqrtPriceX96ToPriceX96(sqrtPriceX96);

        uint256 markTwapX96 = perp.getTWAP(perp.twapWindow, endingTick);
        uint256 minPriceX96 =
            markTwapX96.mulDiv(FixedPoint96.UINT_Q96 - perp.priceImpactBandX96, FixedPoint96.UINT_Q96);
        uint256 maxPriceX96 =
            markTwapX96.mulDiv(FixedPoint96.UINT_Q96 + perp.priceImpactBandX96, FixedPoint96.UINT_Q96);
        if (priceX96 < minPriceX96 || priceX96 > maxPriceX96) {
            revert IPerpManager.PriceImpactTooHigh(priceX96, minPriceX96, maxPriceX96);
        }

        perp.updatePremiumPerSecond(sqrtPriceX96);

        perp.tickGrowthInfo.crossTicksInRange(
            contracts.poolManager,
            poolId,
            startingTick,
            endingTick,
            key.tickSpacing,
            perp.twPremiumX96,
            perp.twPremiumDivBySqrtPriceX96
        );

        (perp.twapState.index, perp.twapState.cardinality) = perp
            .twapState
            .observations
            .write(
            perp.twapState.index,
            uint32(block.timestamp),
            endingTick,
            perp.twapState.cardinality,
            perp.twapState.cardinalityNext
        );

        return (BaseHook.afterSwap.selector, 0);
    }

    function beforeDonate(
        IPerpManager.Contracts memory contracts,
        address sender
    )
        internal
        view
        validateCaller(contracts, sender)
        returns (bytes4)
    {
        return BaseHook.beforeDonate.selector;
    }
}