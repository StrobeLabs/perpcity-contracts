// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.26;

import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { Currency } from "@uniswap/v4-core/src/types/Currency.sol";
import { IPositionManager } from "v4-periphery/src/interfaces/IPositionManager.sol";
import { IUniversalRouter } from "@uniswap/universal-router/contracts/interfaces/IUniversalRouter.sol";
import { Commands } from "@uniswap/universal-router/contracts/libraries/Commands.sol";
import { IV4Router } from "@uniswap/v4-periphery/src/interfaces/IV4Router.sol";
import { Actions } from "@uniswap/v4-periphery/src/libraries/Actions.sol";
import { IPermit2 } from "@uniswap/permit2/src/interfaces/IPermit2.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import { PoolId } from "@uniswap/v4-core/src/types/PoolId.sol";
import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { SafeCast } from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import { IPerpManager } from "../interfaces/IPerpManager.sol";

library UniswapV4Utility {
    using StateLibrary for IPoolManager;
    using SafeCast for uint256;

    error InsufficientOutputAmount(uint256 amountOut, uint256 minAmountOut);
    error ExcessiveInputAmount(uint256 amountIn, uint256 maxAmountIn);

    function approveTokenWithPermit2(
        IPermit2 permit2,
        address approvedAddress,
        IERC20 token,
        uint160 amount,
        uint48 expiration
    )
        internal
    {
        token.approve(address(permit2), type(uint256).max);
        permit2.approve(address(token), approvedAddress, amount, expiration);
    }

    function approveRouterAndPositionManager(
        IPerpManager.Contracts memory externalContracts,
        IERC20 currency0,
        IERC20 currency1
    )
        internal
    {
        IPermit2 permit2 = externalContracts.permit2;
        address router = address(externalContracts.router);
        address positionManager = address(externalContracts.positionManager);

        approveTokenWithPermit2(permit2, router, currency0, type(uint160).max, type(uint48).max);
        approveTokenWithPermit2(permit2, router, currency1, type(uint160).max, type(uint48).max);
        approveTokenWithPermit2(permit2, positionManager, currency0, type(uint160).max, type(uint48).max);
        approveTokenWithPermit2(permit2, positionManager, currency1, type(uint160).max, type(uint48).max);
    }

    function swapExactInSingle(
        IUniversalRouter router,
        PoolKey memory poolKey,
        bool zeroForOne,
        uint128 amountIn,
        uint128 minAmountOut,
        uint24 fee,
        uint256 executionWindow
    )
        internal
        returns (uint128 amountOut)
    {
        // Encode the Universal Router command
        bytes memory commands = abi.encodePacked(uint8(Commands.V4_SWAP));
        bytes[] memory inputs = new bytes[](1);

        // Encode V4Router actions
        bytes memory actions =
            abi.encodePacked(uint8(Actions.SWAP_EXACT_IN_SINGLE), uint8(Actions.SETTLE_ALL), uint8(Actions.TAKE_ALL));

        // Prepare parameters for each action
        bytes[] memory params = new bytes[](3);
        params[0] = abi.encode(
            IV4Router.ExactInputSingleParams({
                poolKey: poolKey,
                zeroForOne: zeroForOne,
                amountIn: amountIn,
                amountOutMinimum: minAmountOut,
                hookData: abi.encode(fee)
            })
        );

        // Get input and output currencies based on swap direction
        Currency inputCurrency = zeroForOne ? poolKey.currency0 : poolKey.currency1;
        Currency outputCurrency = zeroForOne ? poolKey.currency1 : poolKey.currency0;

        // Encode settle and take parameters
        params[1] = abi.encode(inputCurrency, amountIn);
        params[2] = abi.encode(outputCurrency, minAmountOut);

        // Combine actions and params into inputs
        inputs[0] = abi.encode(actions, params);

        // Get balance of output currency before swap, used to calculate amountOut
        uint256 outputCurrencyBalanceBefore = outputCurrency.balanceOfSelf();

        // Execute the swap
        uint256 deadline = block.timestamp + executionWindow;
        router.execute(commands, inputs, deadline);

        // Verify and return the output amount
        uint256 outputCurrencyBalanceAfter = outputCurrency.balanceOfSelf();
        amountOut = (outputCurrencyBalanceAfter - outputCurrencyBalanceBefore).toUint128();
        if (amountOut < minAmountOut) revert InsufficientOutputAmount(amountOut, minAmountOut);
    }

    function swapExactOutSingle(
        IUniversalRouter router,
        PoolKey memory poolKey,
        bool zeroForOne,
        uint128 amountOut,
        uint128 maxAmountIn,
        uint24 fee,
        uint256 executionWindow
    )
        internal
        returns (uint128 amountIn)
    {
        // Encode the Universal Router command
        bytes memory commands = abi.encodePacked(uint8(Commands.V4_SWAP));
        bytes[] memory inputs = new bytes[](1);

        // Encode V4Router actions
        bytes memory actions =
            abi.encodePacked(uint8(Actions.SWAP_EXACT_OUT_SINGLE), uint8(Actions.TAKE_ALL), uint8(Actions.SETTLE_ALL));

        // Prepare parameters for each action
        bytes[] memory params = new bytes[](3);
        params[0] = abi.encode(
            IV4Router.ExactOutputSingleParams({
                poolKey: poolKey,
                zeroForOne: zeroForOne,
                amountOut: amountOut,
                amountInMaximum: maxAmountIn,
                hookData: abi.encode(fee)
            })
        );

        // Get input and output currencies based on swap direction
        Currency inputCurrency = zeroForOne ? poolKey.currency0 : poolKey.currency1;
        Currency outputCurrency = zeroForOne ? poolKey.currency1 : poolKey.currency0;

        // Encode settle and take parameters
        params[1] = abi.encode(outputCurrency, amountOut);
        params[2] = abi.encode(inputCurrency, maxAmountIn);

        // Combine actions and params into inputs
        inputs[0] = abi.encode(actions, params);

        // Get balance of output currency before swap, used to calculate amountOut
        uint256 inputCurrencyBalanceBefore = inputCurrency.balanceOfSelf();

        // Execute the swap
        uint256 deadline = block.timestamp + executionWindow;
        router.execute(commands, inputs, deadline);

        // Verify and return the output amount
        uint256 inputCurrencyBalanceAfter = inputCurrency.balanceOfSelf();
        amountIn = (inputCurrencyBalanceBefore - inputCurrencyBalanceAfter).toUint128();
        if (amountIn > maxAmountIn) revert ExcessiveInputAmount(amountIn, maxAmountIn);
    }

    function mintLiquidityPosition(
        IPositionManager positionManager,
        PoolKey memory poolKey,
        int24 tickLower,
        int24 tickUpper,
        uint256 liquidity,
        uint128 amount0Max,
        uint128 amount1Max,
        uint256 executionWindow
    )
        internal
        returns (uint256 tokenId, uint128 amount0In, uint128 amount1In)
    {
        bytes memory actions = abi.encodePacked(uint8(Actions.MINT_POSITION), uint8(Actions.SETTLE_PAIR));

        bytes[] memory params = new bytes[](2);

        params[0] =
            abi.encode(poolKey, tickLower, tickUpper, liquidity, amount0Max, amount1Max, address(this), bytes(""));
        params[1] = abi.encode(poolKey.currency0, poolKey.currency1);

        tokenId = positionManager.nextTokenId();

        uint256 amount0BalanceBefore = poolKey.currency0.balanceOfSelf();
        uint256 amount1BalanceBefore = poolKey.currency1.balanceOfSelf();

        uint256 deadline = block.timestamp + executionWindow;
        positionManager.modifyLiquidities{ value: 0 }(abi.encode(actions, params), deadline);

        uint256 amount0BalanceAfter = poolKey.currency0.balanceOfSelf();
        uint256 amount1BalanceAfter = poolKey.currency1.balanceOfSelf();

        amount0In = (amount0BalanceBefore - amount0BalanceAfter).toUint128();
        amount1In = (amount1BalanceBefore - amount1BalanceAfter).toUint128();
        if (amount0In > amount0Max) revert ExcessiveInputAmount(amount0In, amount0Max);
        if (amount1In > amount1Max) revert ExcessiveInputAmount(amount1In, amount1Max);
    }

    function burnLiquidityPosition(
        IPositionManager positionManager,
        PoolKey memory poolKey,
        uint256 tokenId,
        uint256 executionWindow
    )
        internal
        returns (uint128 amount0Out, uint128 amount1Out)
    {
        bytes memory actions = abi.encodePacked(uint8(Actions.BURN_POSITION), uint8(Actions.TAKE_PAIR));

        bytes[] memory params = new bytes[](2);
        params[0] = abi.encode(tokenId, 0, 0, bytes(""));
        params[1] = abi.encode(poolKey.currency0, poolKey.currency1, address(this));

        uint256 amount0BalanceBefore = poolKey.currency0.balanceOfSelf();
        uint256 amount1BalanceBefore = poolKey.currency1.balanceOfSelf();

        uint256 deadline = block.timestamp + executionWindow;
        positionManager.modifyLiquidities(abi.encode(actions, params), deadline);

        uint256 amount0BalanceAfter = poolKey.currency0.balanceOfSelf();
        uint256 amount1BalanceAfter = poolKey.currency1.balanceOfSelf();

        amount0Out = (amount0BalanceAfter - amount0BalanceBefore).toUint128();
        amount1Out = (amount1BalanceAfter - amount1BalanceBefore).toUint128();
    }

    function getSqrtPriceX96AndTick(IPoolManager poolManager, PoolId poolId) internal view returns (uint160, int24) {
        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(poolId);
        int24 currentTick = TickMath.getTickAtSqrtPrice(sqrtPriceX96);
        return (sqrtPriceX96, currentTick);
    }

    function isTickInitialized(IPoolManager poolManager, PoolId poolId, int24 tick) internal view returns (bool) {
        (uint128 tickLowerLiquidityGrossBefore,,,) = poolManager.getTickInfo(poolId, tick);
        return tickLowerLiquidityGrossBefore > 0;
    }
}
