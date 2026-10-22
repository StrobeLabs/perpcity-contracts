// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {SafeCastLib} from "solady/src/utils/SafeCastLib.sol";
import {
    MAX_INDEX_X96,
    MAX_SWAP_SQRT_PRICE,
    MAX_TICK,
    MIN_SWAP_SQRT_PRICE,
    MIN_TICK,
    Q96,
    TICK_SPACING,
    USDC
} from "src/libraries/Constants.sol";
import {AdjustTakerParams} from "src/libraries/Structs.sol";

import {Base} from "../../Base.sol";

contract TerminalTickTest is Base {
    using SafeCastLib for *;

    uint128 internal constant TOP_RANGE_LIQUIDITY = 1e12;
    /// @dev The factory's index ceiling in USD ($1e6), which values one perp atom at 1e6 USD atoms.
    uint256 internal constant MAX_INDEX_USD = MAX_INDEX_X96 / Q96;

    function setUp() public override {
        super.setUp();
        // initialize at the market's price ceiling (index 1e6, the inclusive factory bound)
        updateBeacon(MAX_INDEX_X96);
        perp = createPerp(modules);

        // topmost allowed maker range, ending exactly at MAX_TICK
        (, uint160 sqrtC,,) = perp.poolState();
        uint256 amt0Above =
            LiquidityAmounts.getAmount0ForLiquidity(sqrtC, TickMath.getSqrtPriceAtTick(MAX_TICK), TOP_RANGE_LIQUIDITY);
        uint256 amt1Below = LiquidityAmounts.getAmount1ForLiquidity(
            TickMath.getSqrtPriceAtTick(MAX_TICK - TICK_SPACING), sqrtC, TOP_RANGE_LIQUIDITY
        );
        uint128 makerMargin = ((amt0Above * MAX_INDEX_USD + amt1Below) * 12 / 10).toUint128();
        // The terminal-price position needs more collateral than the shared wallet endowment.
        deal(USDC, users.maker1, makerMargin);

        openMaker(makerParams(users.maker1, makerMargin, MAX_TICK - TICK_SPACING, MAX_TICK, TOP_RANGE_LIQUIDITY));
    }

    // Happy paths

    function test_swapLimitConstants_MatchTickMath() public pure {
        assertEq(MAX_SWAP_SQRT_PRICE, TickMath.getSqrtPriceAtTick(MAX_TICK) - 1);
        assertEq(MIN_SWAP_SQRT_PRICE, TickMath.getSqrtPriceAtTick(MIN_TICK));
    }

    /// @dev Perp's upper swap limit must leave allowed maker ranges active after a sweep. Integer amount
    /// rounding can fill the sweep one sqrt-price unit below the endpoint; later closes must remain live.
    function test_openTaker_CannotStrandPoolAtMaxTick() public {
        (, uint160 sqrtC,,) = perp.poolState();
        uint256 amt0Above =
            LiquidityAmounts.getAmount0ForLiquidity(sqrtC, TickMath.getSqrtPriceAtTick(MAX_TICK), TOP_RANGE_LIQUIDITY);
        uint128 takerMargin = (amt0Above * MAX_INDEX_USD / 4).toUint128(); // 25% of notional at the $1e6 index

        // the exact sweep that pre-fix parked the pool at MAX_TICK now fills at the clamped
        // limit one price-wei below the boundary, keeping the top range active
        uint256 posId = openTaker(
            takerParams(
                users.taker1, takerMargin, int256(amt0Above), boundUSwapFeeAtIndex(int256(amt0Above), MAX_INDEX_X96)
            )
        );

        (int24 tickAfter,,,) = perp.poolState();
        assertLt(tickAfter, MAX_TICK, "pool never rests at the terminal tick");

        assertEq(perp.positions(posId).delta.amount0(), int256(amt0Above));
        (,,, uint128 activeLiquidity) = perp.poolState();
        assertGt(activeLiquidity, 0, "topmost maker remains active");

        // the market stays live: a sell (partial close) fills, re-entering the range...
        AdjustTakerParams memory sell = adjustTakerParams(posId, 0, -int256(amt0Above / 10));
        sell.maxTotalFee = boundUSwapFeeAtIndex(sell.perpDelta, MAX_INDEX_X96);
        vm.prank(users.taker1);
        perp.adjustTaker(sell);

        // ...and buys work again afterwards
        AdjustTakerParams memory buy = adjustTakerParams(posId, 0, int256(amt0Above / 20));
        buy.maxTotalFee = boundUSwapFeeAtIndex(buy.perpDelta, MAX_INDEX_X96);
        vm.prank(users.taker1);
        perp.adjustTaker(buy);
        int256 expectedSize = int256(amt0Above - amt0Above / 10 + amt0Above / 20);
        assertEq(perp.positions(posId).delta.amount0(), expectedSize);
        assertEq(perp.openInterest().long, uint256(expectedSize));
        assertEq(perp.openInterest().short, 0);
        assertEq(perp.positionOwner(posId), users.taker1);
    }
}
