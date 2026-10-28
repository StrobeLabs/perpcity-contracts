// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";

// Fixed external addresses by chain. Deployment recipes select the target chain through an import
// alias under `cache/deploy-config/`; local builds and tests use the Arbitrum Sepolia defaults below.

IPoolManager constant ARBITRUM_POOL_MANAGER = IPoolManager(0x360E68faCcca8cA495c1B759Fd9EEe466db9FB32);
address constant ARBITRUM_USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;

IPoolManager constant ARBITRUM_SEPOLIA_POOL_MANAGER = IPoolManager(0xFB3e0C6F74eB1a21CC1Da29aeC80D2Dfe6C9a317);
address constant ARBITRUM_SEPOLIA_USDC = 0xBEF280BefeE2Cb28c20D1E4Cc1da999B4DA0f1fD;

IPoolManager constant POOL_MANAGER = ARBITRUM_SEPOLIA_POOL_MANAGER;
address constant USDC = ARBITRUM_SEPOLIA_USDC;
