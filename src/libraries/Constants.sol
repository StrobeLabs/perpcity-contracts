// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";

/* EXTERNAL CONTRACT ADDRESSES */

// arbitrum sepolia
IPoolManager constant POOL_MANAGER = IPoolManager(0xFB3e0C6F74eB1a21CC1Da29aeC80D2Dfe6C9a317);
address constant USDC = 0xBEF280BefeE2Cb28c20D1E4Cc1da999B4DA0f1fD;

// arbitrum
// IPoolManager constant POOL_MANAGER = IPoolManager(0x360E68faCcca8cA495c1B759Fd9EEe466db9FB32);
// address constant USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;

/* SCALING FACTORS */

uint256 constant Q96 = 0x1000000000000000000000000; // 2^96
int256 constant INT_Q96 = 0x1000000000000000000000000; // 2^96
uint8 constant Q96_RES = 96;
uint24 constant E6 = 1e6;
uint256 constant WAD = 1e18;

/* AMM-RELATED VALUES */

int24 constant TICK_SPACING = 30;
uint160 constant MIN_SQRT_PRICE_X96 = 79228162514264337593543951; // sqrt(1e-6) * 2^96
uint160 constant MAX_SQRT_PRICE_X96 = 79228162514264337593543950336000; // sqrt(1e6) * 2^96
int24 constant MIN_TICK = -138180; // slightly less than TickMath.getTickAtSqrtPrice(MIN_SQRT_PRICE_X96)
int24 constant MAX_TICK = 138180; // slightly more than TickMath.getTickAtSqrtPrice(MAX_SQRT_PRICE_X96)
uint160 constant UNI_MIN_SQRT_PRICE = 4295128740; // copied from uniswap
uint160 constant UNI_MAX_SQRT_PRICE = 1461446703485210103287273052203988822378723970341; // copied from uniswap

/* POOL ACTION NUMBERS */

uint8 constant MODIFY_LIQUIDITY = 0x00;
uint8 constant SWAP = 0x01;
uint8 constant DONATE = 0x02;

/* MISC */

/* FUNDING */

// IFunding documents that the absolute funding rate must be <= 1e18 (100%) per day. Nothing in the
// module ABI enforces it, so PerpLogic clamps the value it reads from the funding module to this cap
// at the consumption boundary (defense-in-depth at the trust boundary), and the reference funding
// module honors the same cap on its own return. Scaled by 1e18, same units as `Rates.fundingPerDay`.
int256 constant MAX_FUNDING_PER_DAY = 1e18;

/* POSITIONING VALUES */

uint128 constant MIN_OPENING_MARGIN = 5e6;
int256 constant INT_MIN_OPENING_MARGIN = 5e6;
uint256 constant ONE_DAY = 1 days;
