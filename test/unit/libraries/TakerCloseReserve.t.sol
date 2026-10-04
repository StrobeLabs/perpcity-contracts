// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {PerpLiquidationLogic} from "src/libraries/PerpLiquidationLogic.sol";
import {E6, Q96} from "src/libraries/Constants.sol";

contract TakerCloseReserveHarness {
    function takerCloseReserve(
        int128 amount0,
        uint256 valAtMark,
        uint256 sqrtMin,
        uint256 sqrtMax,
        uint256 maxSwapFeeE6
    ) external pure returns (uint256) {
        return PerpLiquidationLogic.takerCloseReserve(amount0, valAtMark, sqrtMin, sqrtMax, maxSwapFeeE6);
    }
}

contract TakerCloseReserveTest is Test {
    /// @dev sqrtPriceX96 = k * 2^48 squares back to priceX96 = k^2 with no remainder.
    uint256 internal constant SQRT_UNIT = uint256(1) << 48;
    uint256 internal constant FEE_RATE = 18_600;
    uint256 internal constant MARK_K = 1000;
    uint256 internal constant VAL = MARK_K * MARK_K;

    TakerCloseReserveHarness internal harness;

    function setUp() public {
        harness = new TakerCloseReserveHarness();
    }

    function test_takerCloseReserve_ShortAtAdverseEdgeChargesFeeOnWorseQuote() public view {
        // price 1010^2 / 1000^2 = 1.0201. Fee on the quote exceeds fee on the mark.
        uint256 quote = 1010 * 1010;
        uint256 reserve = harness.takerCloseReserve(-int128(int256(Q96)), VAL, _sqrt(MARK_K), _sqrt(1010), FEE_RATE);
        assertEq(reserve, quote - VAL + _fee(quote));
        assertGt(reserve, (quote - VAL) + _fee(VAL), "fee on the moved quote exceeds fee on mark value");
    }

    function test_takerCloseReserve_LongAtAdverseEdgeChargesFeeOnSmallerQuote() public view {
        uint256 quote = 990 * 990;
        uint256 reserve = harness.takerCloseReserve(int128(int256(Q96)), VAL, _sqrt(990), _sqrt(MARK_K), FEE_RATE);
        assertEq(reserve, VAL - quote + _fee(quote));
        assertLt(reserve, (VAL - quote) + _fee(VAL), "long fee is charged on the smaller quote");
    }

    function test_takerCloseReserve_FavorableShortEdgeReservesNothing() public view {
        uint256 reserve = harness.takerCloseReserve(-int128(int256(Q96)), VAL, _sqrt(800), _sqrt(900), FEE_RATE);
        assertEq(reserve, 0);
    }

    function test_takerCloseReserve_FavorableLongEdgeReservesNothing() public view {
        uint256 reserve = harness.takerCloseReserve(int128(int256(Q96)), VAL, _sqrt(1100), _sqrt(1200), FEE_RATE);
        assertEq(reserve, 0);
    }

    function test_takerCloseReserve_NoRemainderReservesNothing() public view {
        uint256 reserve = harness.takerCloseReserve(0, 0, _sqrt(990), _sqrt(1010), FEE_RATE);
        assertEq(reserve, 0);
        reserve = harness.takerCloseReserve(int128(int256(Q96)), 0, _sqrt(990), _sqrt(1010), FEE_RATE);
        assertEq(reserve, 0);
    }

    function test_takerCloseReserve_ShortRoundsFractionalEdgePriceUp() public view {
        uint256 reserve = harness.takerCloseReserve(-int128(int256(Q96)), Q96, Q96, Q96 + 1, 0);
        // (Q96 + 1)^2 / Q96 = Q96 + 2 + 1/Q96, so buying reserves three quote atoms.
        assertEq(reserve, 3);
    }

    function test_takerCloseReserve_DustShortStillReservesCloseCost() public view {
        uint256 reserve = harness.takerCloseReserve(-1, 0, Q96, Q96, FEE_RATE);
        // Zero rounded mark value does not remove the one-atom buy and its rounded-up fee.
        assertEq(reserve, 2);
    }

    /// @dev Rates above 100% are clamped, so a fee module that overstates its maximum can neither push the reserve
    /// past the loss plus the whole edge quote nor revert the partial through an overflowing fee product.
    function test_takerCloseReserve_RateAbove100PercentIsClamped() public view {
        // Long at the adverse edge: the loss to the edge plus a fee equal to the whole edge quote is the mark value.
        uint256 atCap = harness.takerCloseReserve(int128(int256(Q96)), VAL, _sqrt(990), _sqrt(MARK_K), E6);
        assertEq(atCap, VAL, "100% fee reserves the mark value");
        assertEq(harness.takerCloseReserve(int128(int256(Q96)), VAL, _sqrt(990), _sqrt(MARK_K), E6 + 1), atCap);
        assertEq(
            harness.takerCloseReserve(int128(int256(Q96)), VAL, _sqrt(990), _sqrt(MARK_K), type(uint256).max), atCap
        );

        // Short at the adverse edge: the move plus the whole edge quote.
        uint256 quote = 1010 * 1010;
        atCap = harness.takerCloseReserve(-int128(int256(Q96)), VAL, _sqrt(MARK_K), _sqrt(1010), E6);
        assertEq(atCap, 2 * quote - VAL, "100% fee reserves the move plus the quote");
        assertEq(
            harness.takerCloseReserve(-int128(int256(Q96)), VAL, _sqrt(MARK_K), _sqrt(1010), type(uint256).max), atCap
        );
    }

    function _sqrt(uint256 k) internal pure returns (uint256) {
        return SQRT_UNIT * k;
    }

    function _fee(uint256 quote) internal pure returns (uint256) {
        return (quote * FEE_RATE + 1e6 - 1) / 1e6;
    }
}
