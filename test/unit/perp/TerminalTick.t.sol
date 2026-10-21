// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../Base.sol";
import "src/libraries/Constants.sol";
import "src/libraries/Structs.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {SafeCastLib} from "solady/src/utils/SafeCastLib.sol";

contract TerminalTickTest is Base {
    using SafeCastLib for *;

    uint128 internal constant TOP_RANGE_LIQUIDITY = 1e12;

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
            TickMath.getSqrtPriceAtTick(MAX_TICK - 30), sqrtC, TOP_RANGE_LIQUIDITY
        );
        uint128 makerMargin = ((amt0Above * 1e6 + amt1Below) * 12 / 10).toUint128();
        // The terminal-price position needs more collateral than the shared wallet endowment.
        deal(USDC, users.maker1, makerMargin);

        openMaker(
            OpenMakerParams({
                holder: users.maker1,
                margin: makerMargin,
                tickLower: MAX_TICK - 30,
                tickUpper: MAX_TICK,
                liquidity: TOP_RANGE_LIQUIDITY,
                maxAmt0In: MAX_AMT0_IN,
                maxAmt1In: MAX_AMT1_IN,
                deadline: EXPIRE_AFTER
            })
        );
    }

    function test_swapLimitConstants_MatchTickMath() public pure {
        assertEq(MAX_SWAP_SQRT_PRICE, TickMath.getSqrtPriceAtTick(MAX_TICK) - 1);
        assertEq(MIN_SWAP_SQRT_PRICE, TickMath.getSqrtPriceAtTick(MIN_TICK));
    }

    /// @dev Perp's upper swap limit must leave allowed maker ranges active after a sweep. Integer amount
    /// rounding can fill the sweep one sqrt-price unit below the endpoint; later closes must remain live.
    function test_swap_CannotStrandPoolAtMaxTick() public {
        (, uint160 sqrtC,,) = perp.poolState();
        uint256 amt0Above =
            LiquidityAmounts.getAmount0ForLiquidity(sqrtC, TickMath.getSqrtPriceAtTick(MAX_TICK), TOP_RANGE_LIQUIDITY);
        uint128 takerMargin = (amt0Above * 1e6 / 4).toUint128(); // 25% of notional at the $1e6 index

        // the exact sweep that pre-fix parked the pool at MAX_TICK now fills at the clamped
        // limit one price-wei below the boundary, keeping the top range active
        uint256 posId = openTaker(
            OpenTakerParams({
                holder: users.taker1,
                margin: takerMargin,
                perpDelta: int256(amt0Above),
                amt1Limit: MAX_AMT1_IN,
                maxTotalFee: boundUSwapFeeAtIndex(int256(amt0Above), MAX_INDEX_X96),
                deadline: EXPIRE_AFTER
            })
        );

        (int24 tickAfter,,,) = perp.poolState();
        assertLt(tickAfter, MAX_TICK, "pool never rests at the terminal tick");

        assertEq(perp.positions(posId).delta.amount0(), int256(amt0Above));
        (,,, uint128 activeLiquidity) = perp.poolState();
        assertGt(activeLiquidity, 0, "topmost maker remains active");

        // the market stays live: a sell (partial close) fills, re-entering the range...
        vm.prank(users.taker1);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: posId,
                marginDelta: 0,
                perpDelta: -int256(amt0Above / 10),
                amt1Limit: 0,
                maxTotalFee: boundUSwapFeeAtIndex(-int256(amt0Above / 10), MAX_INDEX_X96),
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );

        // ...and buys work again afterwards
        vm.prank(users.taker1);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: posId,
                marginDelta: 0,
                perpDelta: int256(amt0Above / 20),
                amt1Limit: MAX_AMT1_IN,
                maxTotalFee: boundUSwapFeeAtIndex(int256(amt0Above / 20), MAX_INDEX_X96),
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );
        int256 expectedSize = int256(amt0Above - amt0Above / 10 + amt0Above / 20);
        assertEq(perp.positions(posId).delta.amount0(), expectedSize);
        assertEq(perp.openInterest().long, uint256(expectedSize));
        assertEq(perp.openInterest().short, 0);
        assertEq(perp.positionOwner(posId), users.taker1);
    }
}
