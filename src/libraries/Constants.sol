// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {POOL_MANAGER, USDC} from "deploy-config/ExternalAddresses.sol";

/* EXTERNAL CONTRACT ADDRESSES */

/* SCALING FACTORS */

uint256 constant Q96 = 0x1000000000000000000000000; // 2^96
int256 constant INT_Q96 = 0x1000000000000000000000000; // 2^96
uint256 constant Q128 = 0x100000000000000000000000000000000; // 2^128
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

/* POSITIONING VALUES */

uint128 constant MIN_OPENING_MARGIN = 5e6;
int256 constant INT_MIN_OPENING_MARGIN = 5e6;
uint256 constant ONE_DAY = 1 days;
