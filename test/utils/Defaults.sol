// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Q96} from "src/libraries/Constants.sol";
import {AdjustMakerParams, AdjustTakerParams, OpenMakerParams, OpenTakerParams} from "src/libraries/Structs.sol";

import {SwapFeeUtils} from "./SwapFeeUtils.sol";
import {Users} from "./Types.sol";

/// @notice Default values and position parameters shared by the tests.
abstract contract Defaults is SwapFeeUtils {
    /*//////////////////////////////////////////////////////////////////////////
                                     CONSTANTS
    //////////////////////////////////////////////////////////////////////////*/

    // starting protocol fee (0.01%)
    uint24 internal constant PROTOCOL_FEE = 0.0001e6;
    address internal constant TEST_PERP_GUARD_HOOK = address(0x0000000000000000000000000000000000002AA0);

    // initial index parameter for an identity beacon implementation (50 scaled by 2^96)
    uint256 internal constant INITIAL_INDEX = 50 * Q96;

    // perp parameters
    uint24 internal constant EMA_WINDOW = 10 minutes;
    uint32 internal constant LATENCY = 24 hours;
    bytes32 internal constant PERP_SALT = bytes32("salt");

    // maker position 1 parameters
    uint128 internal constant MAKER_1_MARGIN = 100e6; // 100 USDC
    int24 internal constant MAKER_1_TICK_LOWER = 38700; // ~ $47.93
    int24 internal constant MAKER_1_TICK_UPPER = 39540; // ~ $52.13
    uint128 internal constant MAKER_1_LIQUIDITY = 335000000;

    // maker position 2 parameters
    uint128 internal constant MAKER_2_MARGIN = 100e6; // 100 USDC
    int24 internal constant MAKER_2_TICK_LOWER = 36870; // ~ $39.92
    int24 internal constant MAKER_2_TICK_UPPER = 40950; // ~ $60.03
    uint128 internal constant MAKER_2_LIQUIDITY = 70000000;

    // taker position 1 parameters
    uint128 internal constant TAKER_1_MARGIN = 10e6; // 10 USDC
    int256 internal constant TAKER_1_PERP_DELTA = 0.4e6; // 0.4 perps (long)

    // taker position 2 parameters
    uint128 internal constant TAKER_2_MARGIN = 10e6; // 10 USDC
    int256 internal constant TAKER_2_PERP_DELTA = -0.4e6; // -0.4 perps (short)

    // backstop margin
    uint128 internal constant BACKSTOP_MARGIN = 100e6; // 100 USDC

    // donation amount
    uint128 internal constant DONATION_AMOUNT = 100e6; // 100 USDC

    // reusable position parameters
    uint64 internal constant EXPIRE_AFTER = 30 days;
    uint256 internal constant MAX_AMT0_IN = type(uint256).max;
    uint256 internal constant MAX_AMT1_IN = type(uint256).max;
    uint256 internal constant MIN_AMT0_OUT = 0;
    uint256 internal constant MIN_AMT1_OUT = 0;

    /*//////////////////////////////////////////////////////////////////////////
                                     VARIABLES
    //////////////////////////////////////////////////////////////////////////*/

    Users internal users;

    /*//////////////////////////////////////////////////////////////////////////
                                  POSITION PARAMS
    //////////////////////////////////////////////////////////////////////////*/

    function maker1Params() internal view returns (OpenMakerParams memory) {
        return OpenMakerParams({
            holder: users.maker1,
            margin: MAKER_1_MARGIN,
            tickLower: MAKER_1_TICK_LOWER,
            tickUpper: MAKER_1_TICK_UPPER,
            liquidity: MAKER_1_LIQUIDITY,
            maxAmt0In: MAX_AMT0_IN,
            maxAmt1In: MAX_AMT1_IN,
            deadline: EXPIRE_AFTER
        });
    }

    function maker2Params() internal view returns (OpenMakerParams memory) {
        return OpenMakerParams({
            holder: users.maker2,
            margin: MAKER_2_MARGIN,
            tickLower: MAKER_2_TICK_LOWER,
            tickUpper: MAKER_2_TICK_UPPER,
            liquidity: MAKER_2_LIQUIDITY,
            maxAmt0In: MAX_AMT0_IN,
            maxAmt1In: MAX_AMT1_IN,
            deadline: EXPIRE_AFTER
        });
    }

    function taker1Params() internal view returns (OpenTakerParams memory) {
        return OpenTakerParams({
            holder: users.taker1,
            margin: TAKER_1_MARGIN,
            perpDelta: TAKER_1_PERP_DELTA,
            amt1Limit: MAX_AMT1_IN,
            maxTotalFee: boundUSwapFee(TAKER_1_PERP_DELTA),
            deadline: EXPIRE_AFTER
        });
    }

    function taker2Params() internal view returns (OpenTakerParams memory) {
        return OpenTakerParams({
            holder: users.taker2,
            margin: TAKER_2_MARGIN,
            perpDelta: TAKER_2_PERP_DELTA,
            amt1Limit: MIN_AMT1_OUT,
            maxTotalFee: boundUSwapFee(TAKER_2_PERP_DELTA),
            deadline: EXPIRE_AFTER
        });
    }

    /// @dev Adjusts only the margin of a maker position.
    function makerMarginParams(uint256 posId, int128 marginDelta) internal pure returns (AdjustMakerParams memory) {
        return AdjustMakerParams({
            posId: posId,
            marginDelta: marginDelta,
            liquidityDelta: 0,
            amt0Limit: 0,
            amt1Limit: 0,
            deadline: EXPIRE_AFTER
        });
    }

    /// @dev Adjusts only the margin of a taker position.
    function takerMarginParams(uint256 posId, int128 marginDelta) internal pure returns (AdjustTakerParams memory) {
        return AdjustTakerParams({
            posId: posId,
            marginDelta: marginDelta,
            perpDelta: 0,
            amt1Limit: 0,
            maxTotalFee: 0,
            reduceOnly: false,
            deadline: EXPIRE_AFTER
        });
    }
}
