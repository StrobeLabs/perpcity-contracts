// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";

IPoolManager constant POOL_MANAGER = IPoolManager(0x05E73354cFDd6745C338b50BcFDfA3Aa6fA03408);
address constant USDC = 0xC1a5D4E99BB224713dd179eA9CA2Fa6600706210;

uint256 constant UINT_Q96 = 0x1000000000000000000000000; // 2^96
int256 constant INT_Q96 = 0x1000000000000000000000000; // 2^96
uint256 constant SCALE_1E6 = 1e6; // 10^6

int24 constant TICK_SPACING = 30;
uint32 constant TWAVG_WINDOW = 1 hours;
uint24 constant MIN_OPENING_MARGIN = 1e6; // 1 USDC
uint256 constant INTERVAL = 1 days;
uint160 constant MIN_SQRT_PRICE_x96 = 1e18; // such that squaring and dividing by UINT_Q96 gives > 0

uint256 constant ACCOUNTING_TOKEN_SUPPLY = type(uint120).max;
