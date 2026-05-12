// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";

IPoolManager constant POOL_MANAGER = IPoolManager(0xFB3e0C6F74eB1a21CC1Da29aeC80D2Dfe6C9a317); // arbitrum sepolia
address constant USDC = 0xBEF280BefeE2Cb28c20D1E4Cc1da999B4DA0f1fD; // arbitrum sepolia

// IPoolManager constant POOL_MANAGER = IPoolManager(0x360E68faCcca8cA495c1B759Fd9EEe466db9FB32); // arbitrum
// address constant USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831; // arbitrum

IHooks constant NULL_HOOKS = IHooks(address(0));

uint256 constant Q96 = 0x1000000000000000000000000; // 2^96
uint8 constant Q96_RES = 96;
int256 constant INT_Q96 = 0x1000000000000000000000000; // 2^96
uint24 constant E6 = 1e6; // 10^6

uint256 constant WAD = 1e18;
int256 constant INT_WAD = 1e18;

int24 constant TICK_SPACING = 30;
uint128 constant MIN_OPENING_MARGIN = 5e6;
int256 constant INT_MIN_OPENING_MARGIN = 5e6; // 5 USDC // TODO: smaller name (remove opening)
uint256 constant ONE_DAY = 1 days;
uint160 constant MIN_SQRT_PRICE_X96 = 79228162514264337593543951; // sqrt(1e-6) * 2^96
uint160 constant MAX_SQRT_PRICE_X96 = 79228162514264337593543950336000; // sqrt(1e6) * 2^96
int24 constant MIN_TICK = -138180; // slightly less than TickMath.getTickAtSqrtPrice(MIN_SQRT_PRICE_X96)
int24 constant MAX_TICK = 138180; // slightly more than TickMath.getTickAtSqrtPrice(MAX_SQRT_PRICE_X96)

// these are copied from uniswap
/// @dev The minimum value that can be returned from #getSqrtPriceAtTick. Equivalent to getSqrtPriceAtTick(MIN_TICK)
uint160 constant UNI_MIN_SQRT_PRICE = 4295128740;
/// @dev The maximum value that can be returned from #getSqrtPriceAtTick. Equivalent to getSqrtPriceAtTick(MAX_TICK)
uint160 constant UNI_MAX_SQRT_PRICE = 1461446703485210103287273052203988822378723970341;

/// @dev The action number that corresponds to modifying liquidity in a pool
uint8 constant MODIFY_LIQUIDITY = 0x00;
/// @dev The action number that corresponds to swapping in a pool
uint8 constant SWAP = 0x01;
/// @dev The action number that corresponds to distributing currency1 to LPs in a pool
uint8 constant DONATE = 0x02;
