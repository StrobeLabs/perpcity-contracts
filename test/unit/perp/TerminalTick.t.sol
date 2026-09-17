// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "../../../src/Perp.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "../../../src/libraries/Constants.sol";
import "../../../src/libraries/Errors.sol";
import "../../../src/libraries/Structs.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";

contract TerminalTickTest is Base {
    using SafeTransferLib for address;
    using SafeCastLib for *;

    uint128 internal constant TOP_RANGE_LIQUIDITY = 1e12;

    Perp public perp;
    uint256 public makerPosId;

    function setUp() public override {
        super.setUp();
        // initialize at the market's price ceiling (index 1e6, the inclusive factory bound)
        updateBeacon(MAX_INDEX_X96);
        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER,
                address(marketGovernor),
                modules,
                EMA_WINDOW,
                LATENCY,
                bytes32("terminal-tick"),
                openWithdrawalConfig()
            )
        );

        // topmost allowed maker range, ending exactly at MAX_TICK
        (, uint160 sqrtC,,) = perp.poolState();
        uint256 amt0Above =
            LiquidityAmounts.getAmount0ForLiquidity(sqrtC, TickMath.getSqrtPriceAtTick(MAX_TICK), TOP_RANGE_LIQUIDITY);
        uint256 amt1Below = LiquidityAmounts.getAmount1ForLiquidity(
            TickMath.getSqrtPriceAtTick(MAX_TICK - 30), sqrtC, TOP_RANGE_LIQUIDITY
        );
        uint128 makerMargin = ((amt0Above * 1e6 + amt1Below) * 12 / 10).toUint128();

        deal(USDC, MAKER_1_OPENER, makerMargin);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(perp), makerMargin);
        makerPosId = perp.openMaker(
            OpenMakerParams({
                holder: MAKER_1_HOLDER,
                margin: makerMargin,
                tickLower: MAX_TICK - 30,
                tickUpper: MAX_TICK,
                liquidity: TOP_RANGE_LIQUIDITY,
                maxAmt0In: MAX_AMT0_IN,
                maxAmt1In: MAX_AMT1_IN,
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();
    }

    function test_swapLimitConstants_MatchTickMath() public pure {
        assertEq(MAX_SWAP_SQRT_PRICE, TickMath.getSqrtPriceAtTick(MAX_TICK) - 1);
        assertEq(MIN_SWAP_SQRT_PRICE, TickMath.getSqrtPriceAtTick(MIN_TICK));
    }

    /// @dev Terminal-tick liveness regression: V4 liquidity in [lower, upper) is active only while
    /// currentTick < tickUpper, and all allowed maker ranges have tickUpper <= MAX_TICK. Pre-fix,
    /// a buy sweeping the topmost range could park the pool at currentTick == MAX_TICK, where no
    /// allowed range is active: every subsequent buy (including short closes) reverted until a
    /// sell moved the pool back into the band. Post-fix the swap price limit stops one below
    /// getSqrtPriceAtTick(MAX_TICK), so the exact sweep fails the all-or-nothing fill instead and
    /// the pool can never rest at the terminal tick.
    function test_swap_CannotStrandPoolAtMaxTick() public {
        (, uint160 sqrtC,,) = perp.poolState();
        uint256 amt0Above =
            LiquidityAmounts.getAmount0ForLiquidity(sqrtC, TickMath.getSqrtPriceAtTick(MAX_TICK), TOP_RANGE_LIQUIDITY);
        uint128 takerMargin = (amt0Above * 1e6 / 4).toUint128(); // 25% of notional at the $1e6 index

        deal(USDC, TAKER_1_OPENER, takerMargin);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), takerMargin);

        // the exact sweep that pre-fix parked the pool at MAX_TICK now fills at the clamped
        // limit one price-wei below the boundary, keeping the top range active
        uint256 posId = perp.openTaker(
            OpenTakerParams({
                holder: TAKER_1_HOLDER,
                margin: takerMargin,
                perpDelta: int256(amt0Above),
                amt1Limit: MAX_AMT1_IN,
                maxTotalFee: boundUSwapFeeAtIndex(int256(amt0Above), MAX_INDEX_X96),
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();

        (int24 tickAfter,,,) = perp.poolState();
        assertLt(tickAfter, MAX_TICK, "pool never rests at the terminal tick");

        // buying past the band still fails (the pool rests exactly at the clamped limit, so the
        // pool's own price-limit validation rejects the swap) and cannot strand the pool
        deal(USDC, TAKER_2_OPENER, 100e6);
        vm.startPrank(TAKER_2_OPENER);
        USDC.safeApprove(address(perp), 100e6);
        vm.expectRevert();
        perp.openTaker(
            OpenTakerParams({
                holder: TAKER_2_HOLDER,
                margin: 100e6,
                perpDelta: int256(1000),
                amt1Limit: MAX_AMT1_IN,
                maxTotalFee: boundUSwapFeeAtIndex(1000, MAX_INDEX_X96),
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();

        // the market stays live: a sell (partial close) fills, re-entering the range...
        vm.prank(TAKER_1_HOLDER);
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
        vm.prank(TAKER_1_HOLDER);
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
    }
}
