// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { SafeCastLib } from "solady/src/utils/SafeCastLib.sol";

import { SqrtPriceMath } from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { IPerp } from "src/interfaces/IPerp.sol";
import { E6 } from "src/libraries/Constants.sol";
import { Errors } from "src/libraries/Errors.sol";
import { FeeFund, OpenTakerParams, SwapResult } from "src/libraries/Structs.sol";
import { FlatFees, LiquidityBasedNonLpFees, UnsafeDownstreamFees } from "./../../mocks/Fees.sol";
import { DynamicSwapFeesTestBase } from "./../../utils/DynamicSwapFeesTestBase.sol";
import { TakerActionExpected } from "./../../utils/TakerActionExpected.sol";

contract DynamicSwapFeesUnitTest is DynamicSwapFeesTestBase {
    using SafeCastLib for *;
    using FixedPointMathLib for *;

    // margin of the takers that pay an aggregate swap fee rate of up to 100%
    uint128 internal constant FULL_FEE_TAKER_MARGIN = 100e6;

    /// @dev A safe starting quote cannot authorize an over-100% fee in a later liquidity regime.
    function test_openTaker_Reverts_DownstreamSegmentExceedsAggregateFeeBound() public {
        perp = _createPerp(new UnsafeDownstreamFees(HONEST_LIQUIDITY));
        _openMaker(users.maker1, MAKER_2_TICK_LOWER, MAKER_2_TICK_UPPER, HONEST_LIQUIDITY);
        _openMaker(users.maker2, NARROW_TICK_LOWER, BOUNDARY, JIT_LIQUIDITY);

        OpenTakerParams memory params = takerParams(users.taker1, TAKER_1_MARGIN, TAKER_SIZE, type(uint256).max);
        vm.prank(users.taker1);
        vm.expectRevert(Errors.AggregateSwapFeesTooHigh.selector);
        perp.openTaker(params);
    }

    function test_openTaker_Reverts_ProtocolFeeExceedsRemainingRateBudget() public {
        vm.prank(users.owner);
        protocolFeeManager.setProtocolFee(2);
        perp = _createPerp(new FlatFees(uint24(E6 - 1), 0, 0, 0, 0, 0));
        _openMaker(users.maker1, MAKER_2_TICK_LOWER, MAKER_2_TICK_UPPER, HONEST_LIQUIDITY);
        OpenTakerParams memory params = takerParams(users.taker1, FULL_FEE_TAKER_MARGIN, TAKER_SIZE, type(uint256).max);
        vm.expectRevert(Errors.AggregateSwapFeesTooHigh.selector);
        vm.prank(users.taker1);
        perp.openTaker(params);
    }

    function test_openTaker_AcceptsExactly100PercentAggregateRate() public {
        vm.prank(users.owner);
        protocolFeeManager.setProtocolFee(1);
        perp = _createPerp(new FlatFees(uint24(E6 - 1), 0, 0, 0, 0, 0));
        _openMaker(users.maker1, MAKER_2_TICK_LOWER, MAKER_2_TICK_UPPER, HONEST_LIQUIDITY);
        SwapResult memory expected =
            TakerActionExpected.swap(perp, TAKER_SIZE, MAKER_2_TICK_LOWER, MAKER_2_TICK_UPPER, 1, uint24(E6 - 1), 0, 0);
        OpenTakerParams memory params =
            takerParams(users.taker1, FULL_FEE_TAKER_MARGIN, TAKER_SIZE, uint256(expected.totalFeeAmt));
        params.amt1Limit = expected.delta.amount1().abs();
        vm.expectEmit(address(perp));
        emit IPerp.TakerOpened(perp.nextPosId(), users.taker1, FULL_FEE_TAKER_MARGIN, expected, 0);
        vm.prank(users.taker1);
        uint256 id = perp.openTaker(params);

        assertEq(perp.positions(id).margin, FULL_FEE_TAKER_MARGIN - expected.feeFundFeeAmt);
        FeeFund memory expectedFees;
        expectedFees.creatorFees = expected.creatorFeeAmt.toUint80();
        expectedFees.protocolFees = expected.protocolFeeAmt.toUint80();
        assertEq(perp.feeFund(), expectedFees);
    }

    /// @dev The module interface permits every swap-fee rate to depend on active liquidity. Creator and insurance
    /// amounts use the same segment volumes but round once over the complete swap, preserving flat-rate behavior.
    function test_openTaker_DynamicCreatorAndInsuranceFeesFollowFillVolume() public {
        perp = _createPerp(new LiquidityBasedNonLpFees(HONEST_LIQUIDITY));
        _openMaker(users.maker1, MAKER_2_TICK_LOWER, MAKER_2_TICK_UPPER, HONEST_LIQUIDITY);
        _openMaker(users.maker2, NARROW_TICK_LOWER, BOUNDARY, JIT_LIQUIDITY);

        (, uint160 startingSqrt,,) = perp.poolState();
        uint256 takerId = _openTaker(users.taker1, TAKER_1_MARGIN, TAKER_SIZE);
        (, uint160 endingSqrt,,) = perp.poolState();
        uint160 boundarySqrt = TickMath.getSqrtPriceAtTick(BOUNDARY);
        uint256 firstVolume =
            SqrtPriceMath.getAmount1Delta(startingSqrt, boundarySqrt, HONEST_LIQUIDITY + JIT_LIQUIDITY, true);
        uint256 secondVolume = SqrtPriceMath.getAmount1Delta(boundarySqrt, endingSqrt, HONEST_LIQUIDITY, true);

        uint256 expectedCreatorFee = (firstVolume * 1000 + secondVolume * 3000 + E6 - 1) / E6;
        uint256 expectedInsuranceFee = (firstVolume * 2000 + secondVolume * 4000 + E6 - 1) / E6;
        FeeFund memory fund = perp.feeFund();
        assertEq(fund.creatorFees, expectedCreatorFee, "creator fee follows segment volume");
        assertEq(fund.insurance, expectedInsuranceFee, "insurance fee follows segment volume");
        assertEq(
            TAKER_1_MARGIN - perp.positions(takerId).margin,
            expectedCreatorFee + expectedInsuranceFee,
            "taker pays the weighted fee amounts"
        );
    }
}
