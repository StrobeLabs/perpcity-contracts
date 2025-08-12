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
    using FixedPointMathLib for *;

    modifier validateCaller(IPerpManager.ExternalContracts storage c, address hookSender) {
        // ensures sender hook param is either the router or position manager
        if (hookSender != address(c.router) && hookSender != address(c.posm)) {
            revert IPerpManager.InvalidPeriphery(hookSender, address(c.router), address(c.posm));
        }

        // ensures original caller of action is the hook (perp manager)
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
    )
        internal
        validateCaller(c, sender)
        returns (bytes4)
    {
        PoolId poolId = key.toId();

        (uint160 sqrtPriceX96, int24 currentTick) = c.poolManager.getSqrtPriceX96AndTick(poolId);
        perp.updateTwPremiums(sqrtPriceX96);

        bool isTickLowerInitializedBefore = c.poolManager.isTickInitialized(poolId, params.tickLower);
        bool isTickUpperInitializedBefore = c.poolManager.isTickInitialized(poolId, params.tickUpper);

        // update tick mapping to mimick intialized ticks in uniswap pool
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
        IPerpManager.Perp storage perp,
        IPerpManager.ExternalContracts storage c,
        PoolKey calldata key
    )
        internal
        returns (bytes4, BalanceDelta)
    {
        PoolId poolId = key.toId();

        (uint160 sqrtPriceX96, int24 currentTick) = c.poolManager.getSqrtPriceX96AndTick(poolId);

        // update funding accounting
        perp.updatePremiumPerSecond(sqrtPriceX96);

        // update mark twap
        (perp.twapState.index, perp.twapState.cardinality) = perp.twapState.observations.write(
            perp.twapState.index,
            block.timestamp.toUint32(),
            currentTick,
            perp.twapState.cardinality,
            perp.twapState.cardinalityNext
        );

        return (BaseHook.afterAddLiquidity.selector, BalanceDeltaLibrary.ZERO_DELTA);
    }

    function beforeRemoveLiquidity(
        IPerpManager.Perp storage perp,
        IPerpManager.ExternalContracts storage c,
        PoolKey calldata key
    )
        internal
        returns (bytes4)
    {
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
    )
        internal
        returns (bytes4, BalanceDelta)
    {
        PoolId poolId = key.toId();

        (uint160 sqrtPriceX96, int24 currentTick) = c.poolManager.getSqrtPriceX96AndTick(poolId);

        // update funding accounting
        perp.updatePremiumPerSecond(sqrtPriceX96);

        // update mark twap
        (perp.twapState.index, perp.twapState.cardinality) = perp.twapState.observations.write(
            perp.twapState.index,
            block.timestamp.toUint32(),
            currentTick,
            perp.twapState.cardinality,
            perp.twapState.cardinalityNext
        );

        bool isTickLowerInitializedAfter = c.poolManager.isTickInitialized(poolId, params.tickLower);
        bool isTickUpperInitializedAfter = c.poolManager.isTickInitialized(poolId, params.tickUpper);

        // clear tick mapping to mimick uniswap pool ticks cleared
        if (!isTickLowerInitializedAfter) perp.tickGrowthInfo.clear(params.tickLower);
        if (!isTickUpperInitializedAfter) perp.tickGrowthInfo.clear(params.tickUpper);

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
    )
        internal
        validateCaller(c, sender)
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        PoolId poolId = key.toId();

        (uint160 sqrtPriceX96, int24 startingTick) = c.poolManager.getSqrtPriceX96AndTick(poolId);
        perp.updateTwPremiums(sqrtPriceX96);

        // used in afterSwap to iterate over crossed ticks
        assembly {
            tstore(poolId, startingTick)
        }

        // get fee from hookData; if no fee is charged, skip fee collection
        uint24 fee = abi.decode(hookData, (uint24));
        if (fee == 0) return (BaseHook.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);

        uint256 feeAmount = params.amountSpecified.abs().mulDiv(fee, LPFeeLibrary.MAX_LP_FEE);
        uint256 creatorFeeAmount = feeAmount.mulDiv(perp.tradingFeeCreatorSplitX96, FixedPoint96.UINT_Q96);
        uint256 insuranceFeeAmount = feeAmount.mulDiv(perp.tradingFeeInsuranceSplitX96, FixedPoint96.UINT_Q96);
        uint256 lpFeeAmount = feeAmount - creatorFeeAmount - insuranceFeeAmount;

        // take usd accounting tokens from pool
        // send same amount of usdc to creator's address
        c.poolManager.mint(address(this), key.currency1.toId(), creatorFeeAmount);
        c.usdc.safeTransferFrom(perp.vault, perp.creator, creatorFeeAmount.scale18To6());

        // take usd accounting tokens from pool
        // the vault will keep this amount of usdc instead of it being used for LP fees
        c.poolManager.mint(address(this), key.currency1.toId(), insuranceFeeAmount);

        // send the remainder accounting tokens to liquidity positions
        // they can claim this amount in usdc when they remove liquidity
        c.poolManager.donate(key, 0, lpFeeAmount, bytes(""));

        return (BaseHook.beforeSwap.selector, toBeforeSwapDelta(feeAmount.toInt128(), 0), 0);
    }

    function afterSwap(
        IPerpManager.Perp storage perp,
        IPerpManager.ExternalContracts storage c,
        PoolKey calldata key
    )
        internal
        returns (bytes4, int128)
    {
        PoolId poolId = key.toId();

        (uint160 sqrtPriceX96, int24 endingTick) = c.poolManager.getSqrtPriceX96AndTick(poolId);
        perp.updatePremiumPerSecond(sqrtPriceX96);

        int24 startingTick;
        assembly {
            startingTick := tload(poolId)
        }

        int24 currentTick = startingTick;
        bool isInitialized;

        // iterate over crossed ticks, and cross them in our tick mapping to mimick uniswap pool's ticks
        do {
            (currentTick, isInitialized) =
                c.poolManager.nextInitializedTickWithinOneWord(poolId, currentTick, key.tickSpacing, false);

            if (isInitialized) {
                perp.tickGrowthInfo.cross(currentTick, perp.twPremiumX96, perp.twPremiumDivBySqrtPriceX96);
            }
        } while (!isInitialized || currentTick < endingTick);

        // update mark twap
        (perp.twapState.index, perp.twapState.cardinality) = perp.twapState.observations.write(
            perp.twapState.index,
            block.timestamp.toUint32(),
            endingTick,
            perp.twapState.cardinality,
            perp.twapState.cardinalityNext
        );

        // get mark twap, and calculate price band around it
        uint256 markTwapX96 = perp.getTWAP(perp.twapWindow, endingTick);

        uint256 priceImpactBandLowerX96 = FixedPoint96.UINT_Q96 - perp.priceImpactBandX96;
        uint256 priceImpactBandUpperX96 = FixedPoint96.UINT_Q96 + perp.priceImpactBandX96;

        uint256 minPriceX96 = markTwapX96.mulDiv(priceImpactBandLowerX96, FixedPoint96.UINT_Q96);
        uint256 maxPriceX96 = markTwapX96.mulDiv(priceImpactBandUpperX96, FixedPoint96.UINT_Q96);

        // ensure new price is within price band
        uint256 priceX96 = sqrtPriceX96.toPriceX96();
        if (priceX96 < minPriceX96 || priceX96 > maxPriceX96) {
            revert IPerpManager.PriceImpactTooHigh(priceX96, minPriceX96, maxPriceX96);
        }

        return (BaseHook.afterSwap.selector, 0);
    }

    function beforeDonate(
        IPerpManager.ExternalContracts storage c,
        address sender
    )
        internal
        view
        validateCaller(c, sender)
        returns (bytes4)
    {
        return BaseHook.beforeDonate.selector;
    }
}
