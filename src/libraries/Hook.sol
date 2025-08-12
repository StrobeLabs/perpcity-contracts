// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.26;

import {IPerpManager} from "../interfaces/IPerpManager.sol";
import {FixedPoint96} from "../libraries/FixedPoint96.sol";
import {PerpLogic} from "../libraries/PerpLogic.sol";
import {Tick} from "../libraries/Tick.sol";
import {TickTWAP} from "../libraries/TickTWAP.sol";
import {TokenMath} from "../libraries/TokenMath.sol";
import {UniswapV4Utility} from "../libraries/UniswapV4Utility.sol";
import {MAX_CARDINALITY} from "../utils/Constants.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {BalanceDelta, BalanceDeltaLibrary} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {
    BeforeSwapDelta, BeforeSwapDeltaLibrary, toBeforeSwapDelta
} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {IMsgSender} from "@uniswap/v4-periphery/src/interfaces/IMsgSender.sol";
import {BaseHook} from "@uniswap/v4-periphery/src/utils/BaseHook.sol";

library Hook {
    using PerpLogic for *;
    using Tick for mapping(int24 => Tick.GrowthInfo);
    using UniswapV4Utility for IPoolManager;
    using StateLibrary for IPoolManager;
    using TokenMath for uint256;
    using SafeTransferLib for address;
    using SafeCastLib for *;
    using TickTWAP for TickTWAP.Observation[MAX_CARDINALITY];
    using FixedPointMathLib for uint256;

    // ensures sender hook param is either the router or position manager
    modifier validateCaller(IPerpManager.ExternalContracts storage c, address hookSender) {
        if (hookSender != address(c.router) && hookSender != address(c.posm)) {
            revert IPerpManager.InvalidPeriphery(hookSender, address(c.router), address(c.posm));
        }

        address msgSender = IMsgSender(hookSender).msgSender();
        if (msgSender != address(this)) revert IPerpManager.InvalidCaller(msgSender, address(this));
        _;
    }

    function beforeAddLiquidity(
        IPerpManager.Perp storage perp,
        IPerpManager.ExternalContracts storage c,
        address sender,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params
    ) internal validateCaller(c, sender) returns (bytes4) {
        PoolId poolId = key.toId();

        bool isTickLowerInitializedBefore = c.poolManager.isTickInitialized(poolId, params.tickLower);
        bool isTickUpperInitializedBefore = c.poolManager.isTickInitialized(poolId, params.tickUpper);

        (uint160 sqrtPriceX96, int24 currentTick) = c.poolManager.getSqrtPriceX96AndTick(poolId);

        perp.updateTwPremiums(sqrtPriceX96);

        if (!isTickLowerInitializedBefore) {
            perp.tickGrowthInfo.initialize(
                params.tickLower,
                currentTick,
                Tick.GrowthInfo({
                    twPremiumX96: perp.twPremiumX96,
                    twPremiumDivBySqrtPriceX96: perp.twPremiumDivBySqrtPriceX96
                })
            );
        }
        if (!isTickUpperInitializedBefore) {
            perp.tickGrowthInfo.initialize(
                params.tickUpper,
                currentTick,
                Tick.GrowthInfo({
                    twPremiumX96: perp.twPremiumX96,
                    twPremiumDivBySqrtPriceX96: perp.twPremiumDivBySqrtPriceX96
                })
            );
        }

        return BaseHook.beforeAddLiquidity.selector;
    }

    function afterAddLiquidity(
        IPerpManager.Perp storage perp,
        IPerpManager.ExternalContracts storage c,
        PoolKey calldata key
    ) internal returns (bytes4, BalanceDelta) {
        PoolId poolId = key.toId();

        (uint160 sqrtPriceX96,,,) = c.poolManager.getSlot0(poolId);

        perp.updatePremiumPerSecond(sqrtPriceX96);

        return (BaseHook.afterAddLiquidity.selector, BalanceDeltaLibrary.ZERO_DELTA);
    }

    function beforeRemoveLiquidity(
        IPerpManager.Perp storage perp,
        IPerpManager.ExternalContracts storage c,
        PoolKey calldata key
    ) internal returns (bytes4) {
        PoolId poolId = key.toId();

        (uint160 sqrtPriceX96,,,) = c.poolManager.getSlot0(poolId);

        perp.updateTwPremiums(sqrtPriceX96);

        return BaseHook.beforeRemoveLiquidity.selector;
    }

    function afterRemoveLiquidity(
        IPerpManager.Perp storage perp,
        IPerpManager.ExternalContracts storage c,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params
    ) internal returns (bytes4, BalanceDelta) {
        PoolId poolId = key.toId();

        bool isTickLowerInitializedAfter = c.poolManager.isTickInitialized(poolId, params.tickLower);
        bool isTickUpperInitializedAfter = c.poolManager.isTickInitialized(poolId, params.tickUpper);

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
        IPerpManager.Perp storage perp,
        IPerpManager.ExternalContracts storage c,
        address sender,
        PoolKey calldata key,
        SwapParams calldata params,
        bytes calldata hookData
    ) internal validateCaller(c, sender) returns (bytes4, BeforeSwapDelta, uint24) {
        PoolId poolId = key.toId();
        (uint160 sqrtPriceX96, int24 startingTick) = c.poolManager.getSqrtPriceX96AndTick(poolId);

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
        uint256 feeAmount = absAmountSpecified.mulDiv(fee, LPFeeLibrary.MAX_LP_FEE);

        uint256 creatorFeeAmount = feeAmount.mulDiv(perp.tradingFeeCreatorSplitX96, FixedPoint96.UINT_Q96);
        c.poolManager.mint(address(this), key.currency1.toId(), creatorFeeAmount);
        c.usdc.safeTransferFrom(perp.vault, perp.creator, creatorFeeAmount.scale18To6());

        uint256 insuranceFeeAmount = feeAmount.mulDiv(perp.tradingFeeInsuranceSplitX96, FixedPoint96.UINT_Q96);
        c.poolManager.mint(address(this), key.currency1.toId(), insuranceFeeAmount);

        uint256 lpFeeAmount = feeAmount - creatorFeeAmount - insuranceFeeAmount;
        c.poolManager.donate(key, 0, lpFeeAmount, bytes(""));

        return (BaseHook.beforeSwap.selector, toBeforeSwapDelta(feeAmount.toInt128(), 0), 0);
    }

    function afterSwap(IPerpManager.Perp storage perp, IPerpManager.ExternalContracts storage c, PoolKey calldata key)
        internal
        returns (bytes4, int128)
    {
        PoolId poolId = key.toId();

        int24 startingTick;
        assembly {
            startingTick := tload(poolId)
        }

        (uint160 sqrtPriceX96, int24 endingTick) = c.poolManager.getSqrtPriceX96AndTick(poolId);
        uint256 priceX96 = sqrtPriceX96.toPriceX96();

        uint256 markTwapX96 = perp.getTWAP(perp.twapWindow, endingTick);

        uint256 priceImpactBandLowerX96 = FixedPoint96.UINT_Q96 - perp.priceImpactBandX96;
        uint256 priceImpactBandUpperX96 = FixedPoint96.UINT_Q96 + perp.priceImpactBandX96;

        uint256 minPriceX96 = markTwapX96.mulDiv(priceImpactBandLowerX96, FixedPoint96.UINT_Q96);
        uint256 maxPriceX96 = markTwapX96.mulDiv(priceImpactBandUpperX96, FixedPoint96.UINT_Q96);

        if (priceX96 < minPriceX96 || priceX96 > maxPriceX96) {
            revert IPerpManager.PriceImpactTooHigh(priceX96, minPriceX96, maxPriceX96);
        }

        perp.updatePremiumPerSecond(sqrtPriceX96);

        // perp.tickGrowthInfo.crossTicksInRange(
        //     c.poolManager,
        //     poolId,
        //     startingTick,
        //     endingTick,
        //     key.tickSpacing,
        //     perp.twPremiumX96,
        //     perp.twPremiumDivBySqrtPriceX96
        // );

        int24 currentTick = startingTick;
        bool isInitialized;

        do {
            (currentTick, isInitialized) = UniswapV4Utility.nextInitializedTickWithinOneWord(
                c.poolManager, poolId, currentTick, key.tickSpacing, false
            );

            if (isInitialized) {
                perp.tickGrowthInfo.cross(currentTick, perp.twPremiumX96, perp.twPremiumDivBySqrtPriceX96);
            }
        } while (!isInitialized || currentTick < endingTick);

        (perp.twapState.index, perp.twapState.cardinality) = perp.twapState.observations.write(
            perp.twapState.index,
            uint32(block.timestamp),
            endingTick,
            perp.twapState.cardinality,
            perp.twapState.cardinalityNext
        );

        return (BaseHook.afterSwap.selector, 0);
    }

    function beforeDonate(IPerpManager.ExternalContracts storage c, address sender)
        internal
        view
        validateCaller(c, sender)
        returns (bytes4)
    {
        return BaseHook.beforeDonate.selector;
    }
}
