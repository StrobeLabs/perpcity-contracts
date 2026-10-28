// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

// Re-export the pool manager and USDC addresses for market accounting.
// forge-lint: disable-next-line(unused-import)
import { POOL_MANAGER, USDC } from "deploy-config/ExternalAddresses.sol"; // solhint-disable-line no-unused-import

/*//////////////////////////////////////////////////////////////////////////
                              SCALING FACTORS
//////////////////////////////////////////////////////////////////////////*/

/// @dev Unsigned 2^96 scale for prices and per-perp funding or utilization payments.
uint256 constant Q96 = 0x1000000000000000000000000;
/// @dev Signed 2^96 scale for funding-base accounting.
int256 constant INT_Q96 = 0x1000000000000000000000000;
/// @dev 2^128 scale for fee growth and funding correction per liquidity unit.
uint256 constant Q128 = 0x100000000000000000000000000000000;
/// @dev 2^192 scale for products of funding and inverse square root prices.
uint256 constant Q192 = 1 << 192;
/// @dev Number of fractional bits in Q96 values.
uint8 constant Q96_RES = 96;
/// @dev Scale for swap fees and margin ratios; 1e6 represents 100%.
uint24 constant E6 = 1e6;
/// @dev Scale for daily rates and relative pricing parameters; 1e18 represents 100%.
uint256 constant WAD = 1e18;

/// @dev Maximum protocol swap fee, scaled by 1e6; modules reserve the remaining 99%.
uint24 constant MAX_PROTOCOL_FEE = 0.01e6;

/*//////////////////////////////////////////////////////////////////////////
                             AMM-RELATED VALUES
//////////////////////////////////////////////////////////////////////////*/

/// @dev Tick spacing shared by every market pool.
int24 constant TICK_SPACING = 30;
/// @dev Minimum square root price: sqrt(1e-6), scaled by 2^96.
uint160 constant MIN_SQRT_PRICE_X96 = 79_228_162_514_264_337_593_543_951;
/// @dev Maximum square root price: sqrt(1e6), scaled by 2^96.
uint160 constant MAX_SQRT_PRICE_X96 = 79_228_162_514_264_337_593_543_950_336_000;
/// @dev Lowest maker tick, just below the minimum index-price domain.
int24 constant MIN_TICK = -138_180;
/// @dev Highest maker tick, just above the maximum index-price domain.
int24 constant MAX_TICK = 138_180;
/// @dev Maximum swap square root price: one below the upper maker tick price, keeping ranges active.
uint160 constant MAX_SWAP_SQRT_PRICE = 79_299_443_975_792_720_780_679_863_727_830;
/// @dev Minimum swap square root price: the inclusive lower maker tick price.
uint160 constant MIN_SWAP_SQRT_PRICE = 79_156_945_126_914_824_732_836_954;

/// @dev Maximum beacon index: 1e6, scaled by 2^96.
uint256 constant MAX_INDEX_X96 = Q96 * 1e6;
/// @dev Minimum beacon index: 1e-6, scaled by 2^96 and rounded down.
uint256 constant MIN_INDEX_X96 = Q96 / 1e6;

/*//////////////////////////////////////////////////////////////////////////
                            POOL ACTION NUMBERS
//////////////////////////////////////////////////////////////////////////*/

/// @dev Unlock-callback action code for a maker liquidity change.
uint8 constant MODIFY_LIQUIDITY = 0x00;
/// @dev Unlock-callback action code for a taker swap.
uint8 constant SWAP = 0x01;

/*//////////////////////////////////////////////////////////////////////////
                             POSITIONING VALUES
//////////////////////////////////////////////////////////////////////////*/

/// @dev Minimum margin for opening and withdrawal checks: five USDC in token decimals.
uint128 constant MIN_OPENING_MARGIN = 5e6;
/// @dev Signed minimum margin used by settlement and withdrawal checks.
int256 constant INT_MIN_OPENING_MARGIN = 5e6;
/// @dev Seconds per day used to prorate daily funding and utilization rates.
uint256 constant ONE_DAY = 1 days;
