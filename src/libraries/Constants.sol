// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";

IPoolManager constant POOL_MANAGER = IPoolManager(0x05E73354cFDd6745C338b50BcFDfA3Aa6fA03408);
address constant USDC = 0xC1a5D4E99BB224713dd179eA9CA2Fa6600706210;

uint256 constant UINT_Q96 = 0x1000000000000000000000000; // 2^96
int256 constant INT_Q96 = 0x1000000000000000000000000; // 2^96
uint24 constant SCALE_1E6 = 1e6; // 10^6
uint24 constant ONE_HALF = 5e5; // 1/2 * 10^6

uint256 constant WAD = 1e18;
uint256 constant WAD_ONE_PERCENT = 1e16; // 1% scaled by 1e18

int24 constant TICK_SPACING = 30;
uint32 constant TWAVG_WINDOW = 1 hours;
uint24 constant MIN_OPENING_MARGIN = 5e6; // 5 USDC
uint256 constant INTERVAL = 1 days;
uint160 constant MIN_SQRT_PRICE_X96 = 2505414483750479311864138016; // sqrt(0.001) * 2^96
uint160 constant MAX_SQRT_PRICE_X96 = 2505414483750479311864138015696; // sqrt(1000) * 2^96
int24 constant MIN_TICK = -69090; // slightly less than TickMath.getTickAtSqrtPrice(MIN_SQRT_PRICE_X96)
int24 constant MAX_TICK = 69090; // slightly more than TickMath.getTickAtSqrtPrice(MAX_SQRT_PRICE_X96)

uint256 constant ACCOUNTING_TOKEN_SUPPLY = type(uint120).max;
