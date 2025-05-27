// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import {console2} from "forge-std/console2.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {CurrencyLibrary, Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {TestnetUSDC} from "../src/testnet/TestnetUSDC.sol";
import {TestnetBeacon} from "../src/testnet/TestnetBeacon.sol";
import {PerpHook} from "../src/PerpHook.sol";
import {Perp} from "../src/Perp.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";

import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {EasyPosm} from "./utils/EasyPosm.sol";
import {Fixtures} from "./utils/Fixtures.sol";

contract PerpTest is Test, Fixtures {
    using EasyPosm for IPositionManager;
    using PoolIdLibrary for PoolKey;
    using CurrencyLibrary for Currency;
    using StateLibrary for IPoolManager;

    int24 constant TICK_SPACING = 60;

    TestnetUSDC usdc;
    TestnetBeacon beacon;
    PerpHook hook;
    Perp perp;
    // PoolId poolId;

    // uint256 tokenId;
    // int24 tickLower;
    // int24 tickUpper;

    address maker = vm.addr(1);
    address taker = vm.addr(2);

    function setUp() public {
        // creates the pool manager, utility routers
        deployFreshManagerAndRouters();

        deployPosm(manager);

        usdc = new TestnetUSDC();

        beacon = new TestnetBeacon();

        // Deploy the hook to an address with the correct flags
        address flags = address(
            uint160(
                Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | 
                Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG | 
                Hooks.BEFORE_DONATE_FLAG
            ) ^ (0x4444 << 144) // Namespace the hook to avoid collisions
        );
        bytes memory constructorArgs = abi.encode(manager); //Add all the necessary constructor arguments from the hook
        deployCodeTo("PerpHook.sol:PerpHook", constructorArgs, flags);
        hook = PerpHook(flags);

        perp = new Perp(
            address(usdc),
            0,
            TICK_SPACING,
            address(manager),
            address(posm),
            address(actionsRouter),
            address(permit2),
            0,
            type(uint256).max,
            0,
            10,
            560_076_587_840_031_234_676_407_445_772_493_729, // 2 ** 96 *sqrt(50e6)
            address(beacon),
            address(hook)
        );

        // constructor(
        //     address usdc,
        //     uint24 tradingFee,
        //     int24 tickSpacing,
        //     address poolManager,
        //     address positionManager,
        //     address router,
        //     address permit2,
        //     uint256 minMargin,
        //     uint256 maxMargin,
        //     uint256 minOpeningLeverage,
        //     uint256 maxOpeningLeverage,
        //     uint160 startingPrice,
        //     address _beacon,
        //     address hook
        // )

        // // Create the pool
        // key = PoolKey(currency0, currency1, 3000, 60, IHooks(hook));
        // poolId = key.toId();
        // manager.initialize(key, SQRT_PRICE_1_1);

        // // Provide full-range liquidity to the pool
        // tickLower = TickMath.minUsableTick(key.tickSpacing);
        // tickUpper = TickMath.maxUsableTick(key.tickSpacing);

        // uint128 liquidityAmount = 100e18;

        // (uint256 amount0Expected, uint256 amount1Expected) = LiquidityAmounts.getAmountsForLiquidity(
        //     SQRT_PRICE_1_1,
        //     TickMath.getSqrtPriceAtTick(tickLower),
        //     TickMath.getSqrtPriceAtTick(tickUpper),
        //     liquidityAmount
        // );

        // (tokenId,) = posm.mint(
        //     key,
        //     tickLower,
        //     tickUpper,
        //     liquidityAmount,
        //     amount0Expected + 1,
        //     amount1Expected + 1,
        //     address(this),
        //     block.timestamp,
        //     ZERO_BYTES
        // );
    }

    // function testCounterHooks() public {
    //     // positions were created in setup()
    //     assertEq(hook.beforeAddLiquidityCount(poolId), 1);
    //     assertEq(hook.beforeRemoveLiquidityCount(poolId), 0);

    //     assertEq(hook.beforeSwapCount(poolId), 0);
    //     assertEq(hook.afterSwapCount(poolId), 0);

    //     // Perform a test swap //
    //     bool zeroForOne = true;
    //     int256 amountSpecified = -1e18; // negative number indicates exact input swap!
    //     BalanceDelta swapDelta = swap(key, zeroForOne, amountSpecified, ZERO_BYTES);
    //     // ------------------- //

    //     assertEq(int256(swapDelta.amount0()), amountSpecified);

    //     assertEq(hook.beforeSwapCount(poolId), 1);
    //     assertEq(hook.afterSwapCount(poolId), 1);
    // }

    // function testLiquidityHooks() public {
    //     // positions were created in setup()
    //     assertEq(hook.beforeAddLiquidityCount(poolId), 1);
    //     assertEq(hook.beforeRemoveLiquidityCount(poolId), 0);

    //     // remove liquidity
    //     uint256 liquidityToRemove = 1e18;
    //     posm.decreaseLiquidity(
    //         tokenId,
    //         liquidityToRemove,
    //         MAX_SLIPPAGE_REMOVE_LIQUIDITY,
    //         MAX_SLIPPAGE_REMOVE_LIQUIDITY,
    //         address(this),
    //         block.timestamp,
    //         ZERO_BYTES
    //     );

    //     assertEq(hook.beforeAddLiquidityCount(poolId), 1);
    //     assertEq(hook.beforeRemoveLiquidityCount(poolId), 1);
    // }

    function testOpenMakerPosition() public {
        usdc.mint(maker, 100e6);

        vm.startPrank(maker);
        usdc.approve(address(perp), 100e6);

        int24 tickLower = TickMath.minUsableTick(TICK_SPACING);
        int24 tickUpper = TickMath.maxUsableTick(TICK_SPACING);

        uint128 liquidity = LiquidityAmounts.getLiquidityForAmount1(TickMath.getSqrtPriceAtTick(tickLower), TickMath.getSqrtPriceAtTick(tickUpper), 100e6);

        perp.openMakerPosition(100e6, liquidity, TickMath.minUsableTick(TICK_SPACING), TickMath.maxUsableTick(TICK_SPACING));

        vm.stopPrank();
    }
}