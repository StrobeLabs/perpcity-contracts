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

/* PRICE-INPUT INTEGRITY (mechanisms G + I) */

/// @dev Price/index domain the AMM and mark accounting can represent (== the price square of
/// MIN/MAX_SQRT_PRICE_X96, i.e. the domain PerpFactory accepts at market creation). A live beacon
/// index is *saturated* into this band before it enters EMA/mark state (mechanism G) so an
/// out-of-domain report can neither poison mark-priced accounting nor brick the market via an
/// unchecked/overflowing downcast. Saturation is deliberately fail-safe: a bad index degrades to a
/// domain boundary, it never reverts the accrual path.
uint128 constant MIN_PRICE_X96 = 79228162514264337593543; // 1e-6 * 2^96, rounded down
uint128 constant MAX_PRICE_X96 = 79228162514264337593543950336000000; // 1e6 * 2^96

/// @dev Maximum age a beacon index may reach before consumers reject it (mechanism G, rd1-H-10).
/// Enforced fail-closed, but only for beacons that expose freshness metadata (an `updatedAt()`
/// accessor). The current IBeacon interface exposes none (rd2-I-01), so IdentityBeacon-style
/// beacons remain trusted-fresh operationally until that accessor is added; the seam is already in
/// place to gate them the moment it exists.
uint256 constant MAX_INDEX_AGE = 1 hours;

/// @dev Minimum in-range V4 liquidity required before a live slot0 observation may be blended into
/// AMM oracle/EMA state (mechanism I, rd2-M-12 / rd3-M-04 / rd3-I-10). Below it the AMM spot is
/// economically unbacked (a dust/zero-liquidity gap lets an attacker or a stale write drive slot0
/// for free), so the observation is re-anchored to the beacon index instead of being ingested.
/// Sits far above the dust regime (1–128 liquidity) and far below any real maker (handlers/tests
/// mint >= 1e7), so normal operation is untouched.
uint128 constant MIN_ACTIVE_LIQUIDITY = 1e6;

/* POOL ACTION NUMBERS */

uint8 constant MODIFY_LIQUIDITY = 0x00;
uint8 constant SWAP = 0x01;
uint8 constant DONATE = 0x02;

/* MISC */

/* POSITIONING VALUES */

uint128 constant MIN_OPENING_MARGIN = 5e6;
int256 constant INT_MIN_OPENING_MARGIN = 5e6;
uint256 constant ONE_DAY = 1 days;
