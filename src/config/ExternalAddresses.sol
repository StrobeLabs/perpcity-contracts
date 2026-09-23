// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";

/// @title ExternalAddresses
/// @notice External contracts a market depends on. The values are chain-specific: this checked-in copy holds
/// the local/test defaults, and `just deploy` regenerates it under `cache/deploy-config/` from the target
/// chain's `.env` entries and remaps `deploy-config/` there. Do not hand-edit either copy.

/// @dev The Uniswap V4 PoolManager on the target chain.
IPoolManager constant POOL_MANAGER = IPoolManager(0xFB3e0C6F74eB1a21CC1Da29aeC80D2Dfe6C9a317);

/// @dev The USDC token on the target chain, used as margin.
address constant USDC = 0xBEF280BefeE2Cb28c20D1E4Cc1da999B4DA0f1fD;
