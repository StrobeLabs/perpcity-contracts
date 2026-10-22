// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Test} from "forge-std/Test.sol";
import {FixedPointMathLib} from "solady/src/utils/FixedPointMathLib.sol";
import {Q96} from "src/libraries/Constants.sol";
import {
    AdjustMakerParams,
    AdjustTakerParams,
    OpenMakerParams,
    OpenTakerParams,
    WithdrawalConfig
} from "src/libraries/Structs.sol";

import {SwapFeeUtils} from "./SwapFeeUtils.sol";
import {Users} from "./Types.sol";

/// @notice Default values, users and position parameters shared by the tests. Tests that need no market inherit it
/// directly; `Base` deploys the protocol on top of it.
abstract contract Defaults is Test, SwapFeeUtils {
    using FixedPointMathLib for uint256;

    /*//////////////////////////////////////////////////////////////////////////
                                     CONSTANTS
    //////////////////////////////////////////////////////////////////////////*/

    // starting protocol fee (0.01%)
    uint24 internal constant PROTOCOL_FEE = 0.0001e6;
    uint256 internal constant INITIAL_USDC_BALANCE = 1_000_000e6;
    address internal constant TEST_PERP_GUARD_HOOK = address(0x0000000000000000000000000000000000002AA0);

    // initial index parameter for an identity beacon implementation (50 scaled by 2^96)
    uint256 internal constant INITIAL_INDEX = 50 * Q96;

    // perp parameters
    uint24 internal constant EMA_WINDOW = 10 minutes;
    uint32 internal constant LATENCY = 24 hours;
    bytes32 internal constant PERP_SALT = bytes32("salt");

    // default module parameters: mark premium cap (10% of the index) and price-impact band (10% around the mark)
    uint256 internal constant MAX_PREMIUM_RATIO = 0.1e18;
    uint256 internal constant PRICE_IMPACT_BOUND = 0.1e18;

    // wide price-impact bound (99%) for the utilization tests
    uint256 internal constant WIDE_BAND = 0.99e18;

    // default dynamic-fee configuration
    uint24 internal constant C_FEE = 0.0001e6;
    uint24 internal constant INS_FEE = 0.001e6;
    uint24 internal constant START_FEE = 0.01e6;
    uint24 internal constant TARGET_FEE = 0.0001e6;
    uint128 internal constant LIQUIDITY_DECAY = 15_000_000;
    uint24 internal constant VOLATILITY_SCALER = 0.2e6;
    uint24 internal constant MAX_FEE_MULTIPLIER = 2e6;
    uint256 internal constant TARGET_UTILIZATION = 0.8e18;
    uint256 internal constant SLOPE_BEFORE_TARGET = 0.0125e18;
    uint256 internal constant SLOPE_AFTER_TARGET = 0.45e18;

    // timelock on margin-ratio updates in the MarginRatios module tests
    uint48 internal constant UPDATE_DELAY = 2 days;

    // delay of the market governor timelock and of the default margin-ratio module
    uint256 internal constant TIMELOCK_DELAY = 2 days;

    // challenge window of every withdrawal controller
    uint48 internal constant CHALLENGE_WINDOW = 1 days;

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

    // maker range entirely below the default AMM price (~$39.92 - ~$47.93)
    int24 internal constant BELOW_TICK_LOWER = 36870;
    int24 internal constant BELOW_TICK_UPPER = 38700;
    uint128 internal constant BELOW_LIQUIDITY = 100000000;

    // maker range wholly below the default price: a full removal returns no perps and one USD atom less than the
    // open paid
    int24 internal constant FLAT_TICK_LOWER = 36000;
    int24 internal constant FLAT_TICK_UPPER = 36990;
    uint128 internal constant FLAT_LIQUIDITY = 220_000_000;

    // tick-bitmap word boundary just below the default index tick: 5 * 256 * TICK_SPACING
    int24 internal constant WORD_BOUNDARY_TICK = 38400;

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
    /// @dev Every address made by `createUser`, which `Base.fundApproveUsers` iterates.
    address[] internal allUsers;

    /*//////////////////////////////////////////////////////////////////////////
                                       USERS
    //////////////////////////////////////////////////////////////////////////*/

    function createUsers() internal {
        users.attacker = createUser("attacker");
        users.backstopper = createUser("backstopper");
        users.donor = createUser("donor");
        users.feeRecipient = createUser("feeRecipient");
        users.liquidationFeeRecipient = createUser("liquidationFeeRecipient");
        users.liquidator = createUser("liquidator");
        users.maker1 = createUser("maker1");
        users.maker2 = createUser("maker2");
        users.owner = createUser("owner");
        users.perpOwner = createUser("perpOwner");
        users.positionRecipient = createUser("positionRecipient");
        users.taker1 = createUser("taker1");
        users.taker2 = createUser("taker2");
    }

    /// @dev Creates a labeled address and records it, so every market `Base.createPerp` creates afterwards may spend
    /// its USDC.
    function createUser(string memory name) internal returns (address user) {
        user = makeAddr(name);
        allUsers.push(user);
    }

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

    /// @dev Maker 1's params over the flat below-price range.
    function flatMakerParams() internal view returns (OpenMakerParams memory params) {
        params = maker1Params();
        params.tickLower = FLAT_TICK_LOWER;
        params.tickUpper = FLAT_TICK_UPPER;
        params.liquidity = FLAT_LIQUIDITY;
    }

    /// @dev Maker params with loose amount limits and the default deadline.
    function makerParams(address holder, uint128 margin, int24 tickLower, int24 tickUpper, uint128 liquidity)
        internal
        pure
        returns (OpenMakerParams memory)
    {
        return OpenMakerParams({
            holder: holder,
            margin: margin,
            tickLower: tickLower,
            tickUpper: tickUpper,
            liquidity: liquidity,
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

    /// @dev Taker params with the default fee cap and a loose price limit for the swap direction.
    function takerParams(address holder, uint128 margin, int256 perpDelta)
        internal
        pure
        returns (OpenTakerParams memory)
    {
        return takerParams(holder, margin, perpDelta, boundUSwapFee(perpDelta));
    }

    /// @dev Taker params with an explicit fee cap and a loose price limit for the swap direction.
    function takerParams(address holder, uint128 margin, int256 perpDelta, uint256 maxTotalFee)
        internal
        pure
        returns (OpenTakerParams memory)
    {
        return OpenTakerParams({
            holder: holder,
            margin: margin,
            perpDelta: perpDelta,
            amt1Limit: perpDelta > 0 ? MAX_AMT1_IN : MIN_AMT1_OUT,
            maxTotalFee: maxTotalFee,
            deadline: EXPIRE_AFTER
        });
    }

    /// @dev Adjusts only the margin of a maker position.
    function makerMarginParams(uint256 posId, int128 marginDelta) internal pure returns (AdjustMakerParams memory) {
        return adjustMakerParams(posId, marginDelta, 0);
    }

    /// @dev Adjusts a maker with loose amount limits for the liquidity direction and the default deadline.
    function adjustMakerParams(uint256 posId, int128 marginDelta, int128 liquidityDelta)
        internal
        pure
        returns (AdjustMakerParams memory)
    {
        return AdjustMakerParams({
            posId: posId,
            marginDelta: marginDelta,
            liquidityDelta: liquidityDelta,
            amt0Limit: liquidityDelta > 0 ? MAX_AMT0_IN : MIN_AMT0_OUT,
            amt1Limit: liquidityDelta > 0 ? MAX_AMT1_IN : MIN_AMT1_OUT,
            deadline: EXPIRE_AFTER
        });
    }

    /// @dev Adjusts only the margin of a taker position.
    function takerMarginParams(uint256 posId, int128 marginDelta) internal pure returns (AdjustTakerParams memory) {
        return adjustTakerParams(posId, marginDelta, 0);
    }

    /// @dev Adjusts a taker with the default fee cap and a loose price limit for the swap direction.
    function adjustTakerParams(uint256 posId, int128 marginDelta, int256 perpDelta)
        internal
        pure
        returns (AdjustTakerParams memory)
    {
        return adjustTakerParams(posId, marginDelta, perpDelta, false);
    }

    /// @dev Uses the default swap limits with an explicit reduce-only flag.
    function adjustTakerParams(uint256 posId, int128 marginDelta, int256 perpDelta, bool reduceOnly)
        internal
        pure
        returns (AdjustTakerParams memory)
    {
        return adjustTakerParams(posId, marginDelta, perpDelta, reduceOnly, perpDelta > 0 ? MAX_AMT1_IN : MIN_AMT1_OUT);
    }

    /// @dev Uses the default fee cap and deadline with an explicit reduce-only flag and price limit.
    function adjustTakerParams(uint256 posId, int128 marginDelta, int256 perpDelta, bool reduceOnly, uint256 amt1Limit)
        internal
        pure
        returns (AdjustTakerParams memory)
    {
        return AdjustTakerParams({
            posId: posId,
            marginDelta: marginDelta,
            perpDelta: perpDelta,
            amt1Limit: amt1Limit,
            maxTotalFee: boundUSwapFee(perpDelta),
            reduceOnly: reduceOnly,
            deadline: EXPIRE_AFTER
        });
    }

    /*//////////////////////////////////////////////////////////////////////////
                                 WITHDRAWAL CONFIG
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev The config of every market `createPerp` creates: no test payout can drain the bucket, so payouts are
    /// instant unless a test lowers the limit. Only the gas benchmarks depend on the refill: it restores the bucket
    /// before each payout, which their payout rows are measured with.
    function openWithdrawalConfig() internal pure returns (WithdrawalConfig memory) {
        return WithdrawalConfig({
            capacity: type(uint128).max, refillPerSecond: type(uint128).max, challengeWindow: CHALLENGE_WINDOW
        });
    }

    /*//////////////////////////////////////////////////////////////////////////
                                       PRICES
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev An index whose sqrt price sits midway inside [`tick`, `tick` + 1], so a market created at it starts with
    /// its pool at `tick`.
    function indexInsideTick(int24 tick) internal pure returns (uint256) {
        uint256 sqrtLower = TickMath.getSqrtPriceAtTick(tick);
        uint256 sqrtUpper = TickMath.getSqrtPriceAtTick(tick + 1);
        uint256 sqrtMid = sqrtLower + (sqrtUpper - sqrtLower) / 2;
        return sqrtMid.fullMulDiv(sqrtMid, Q96);
    }
}
