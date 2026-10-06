// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

// re-exported: consumers import POOL_MANAGER and USDC from this file
// forge-lint: disable-next-line(unused-import)
import {POOL_MANAGER, USDC} from "deploy-config/ExternalAddresses.sol";

/*//////////////////////////////////////////////////////////////////////////
                              SCALING FACTORS
//////////////////////////////////////////////////////////////////////////*/

uint256 constant Q96 = 0x1000000000000000000000000; // 2^96
int256 constant INT_Q96 = 0x1000000000000000000000000; // 2^96
uint256 constant Q128 = 0x100000000000000000000000000000000; // 2^128
uint256 constant Q192 = 1 << 192;
uint8 constant Q96_RES = 96;
uint24 constant E6 = 1e6;
uint256 constant WAD = 1e18;
/// @dev ln(Q128 / WAD), WAD-scaled: expWad(LN_Q128_OVER_WAD - x) returns e^(-x) scaled by Q128 instead of WAD.
int256 constant LN_Q128_OVER_WAD = 47276307437780177293;

/// @dev The protocol fee can never exceed 1% of swap volume. Fee modules reserve this allowance so their creator,
/// insurance, and maximum LP fees cannot exceed the remaining 99%.
uint24 constant MAX_PROTOCOL_FEE = 0.01e6;

/*//////////////////////////////////////////////////////////////////////////
                             AMM-RELATED VALUES
//////////////////////////////////////////////////////////////////////////*/

int24 constant TICK_SPACING = 30;
uint160 constant MIN_SQRT_PRICE_X96 = 79228162514264337593543951; // sqrt(1e-6) * 2^96
uint160 constant MAX_SQRT_PRICE_X96 = 79228162514264337593543950336000; // sqrt(1e6) * 2^96
int24 constant MIN_TICK = -138180; // slightly less than TickMath.getTickAtSqrtPrice(MIN_SQRT_PRICE_X96)
int24 constant MAX_TICK = 138180; // slightly more than TickMath.getTickAtSqrtPrice(MAX_SQRT_PRICE_X96)
/// @dev Swap price limits clamped to the allowed maker tick band. V4 liquidity in [lower, upper) is
/// active only while currentTick < tickUpper, so the pool must never rest at MAX_TICK (all allowed
/// ranges inactive; buys would revert until a sell re-enters the band). Buys stop one below
/// TickMath.getSqrtPriceAtTick(MAX_TICK) so the tick stays < MAX_TICK; sells stop exactly at
/// TickMath.getSqrtPriceAtTick(MIN_TICK), which is safe because the lower bound is inclusive.
uint160 constant MAX_SWAP_SQRT_PRICE = 79299443975792720780679863727830; // getSqrtPriceAtTick(MAX_TICK) - 1
uint160 constant MIN_SWAP_SQRT_PRICE = 79156945126914824732836954; // getSqrtPriceAtTick(MIN_TICK)

/// @dev Matches the Uniswap pool band.
uint256 constant MAX_INDEX_X96 = Q96 * 1e6;
uint256 constant MIN_INDEX_X96 = Q96 / 1e6;

/*//////////////////////////////////////////////////////////////////////////
                            POOL ACTION NUMBERS
//////////////////////////////////////////////////////////////////////////*/

uint8 constant MODIFY_LIQUIDITY = 0x00;
uint8 constant SWAP = 0x01;

/*//////////////////////////////////////////////////////////////////////////
                             POSITIONING VALUES
//////////////////////////////////////////////////////////////////////////*/

uint128 constant MIN_OPENING_MARGIN = 5e6;
int256 constant INT_MIN_OPENING_MARGIN = 5e6;
uint256 constant ONE_DAY = 1 days;
