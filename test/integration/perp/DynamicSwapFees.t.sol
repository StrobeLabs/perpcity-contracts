// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FixedPointMathLib} from "solady/src/utils/FixedPointMathLib.sol";
import {IFees} from "src/interfaces/modules/IFees.sol";
import {IPerp} from "src/interfaces/IPerp.sol";
import {E6, TICK_SPACING} from "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import {FeeFund, Modules, OpenTakerParams, Position, PricePair, SwapResult} from "src/libraries/Structs.sol";
import {Fees} from "src/modules/Fees.sol";
import {Perp} from "src/Perp.sol";

import {Base} from "../../Base.sol";
import {TakerActionExpected} from "../../utils/TakerActionExpected.sol";
import {FlatFees, LiquidityBasedNonLpFees, UnsafeDownstreamFees} from "../../mocks/Fees.sol";

contract DynamicSwapFeesTest is Base {
    using FixedPointMathLib for *;

    /// @dev Active liquidity of the honest maker; the liquidity-dependent fee mocks switch regime above it.
    uint128 internal constant HONEST_LIQUIDITY = 335e6;

    // the narrow JIT or dust range spans the tick spacing just below BOUNDARY
    int24 internal constant BOUNDARY = 39150;
    int24 internal constant NARROW_TICK_LOWER = BOUNDARY - TICK_SPACING;

    uint128 internal constant JIT_LIQUIDITY = 5 * HONEST_LIQUIDITY;
    uint128 internal constant DUST_LIQUIDITY = 1e6;
    uint128 internal constant MAKER_MARGIN = 1_000e6;
    int256 internal constant TAKER_SIZE = 0.2e6;

    // margin of the takers that pay an aggregate swap fee rate of up to 100%
    uint128 internal constant FULL_FEE_TAKER_MARGIN = 100e6;

    Fees internal dynamicFees;

    function setUp() public override {
        super.setUp();

        vm.prank(users.owner);
        protocolFeeManager.setProtocolFee(0);
        dynamicFees = new Fees(
            users.owner,
            0,
            0,
            Fees.LpFeeConfig(PRODUCTION_LP_FEE, TARGET_LP_FEE, HONEST_LIQUIDITY, 0, E6),
            TARGET_UTILIZATION,
            SLOPE_BEFORE_TARGET,
            SLOPE_AFTER_TARGET,
            0
        );
        vm.label(address(dynamicFees), "dynamicFees");
        updateBeacon(indexInsideTick(BOUNDARY - 1));
        perp = _createPerp(dynamicFees);
    }

    // Reverts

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

    // Happy paths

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
        assertEq(perp.feeFund().creatorFees, expected.creatorFeeAmt);
        assertEq(perp.feeFund().protocolFees, expected.protocolFeeAmt);
        assertEq(perp.feeFund().insurance, 0);
    }

    /// @dev A narrow, high-liquidity range fills little volume before the honest range takes over. The honest
    /// fill must use the fee quoted for its own active liquidity, not the JIT-inflated starting liquidity.
    function test_openTaker_JitLiquidityDoesNotDiscountDownstreamFill() public {
        _openMaker(users.maker1, MAKER_2_TICK_LOWER, MAKER_2_TICK_UPPER, HONEST_LIQUIDITY);
        _openMaker(users.maker2, NARROW_TICK_LOWER, BOUNDARY, JIT_LIQUIDITY);

        _assertTwoSegmentBuyFee(HONEST_LIQUIDITY + JIT_LIQUIDITY, HONEST_LIQUIDITY);
    }

    /// @dev A dust range fills little volume before the downstream maker takes over. Its high starting rate
    /// must not be charged on the downstream maker's much larger fill.
    function test_openTaker_DustLiquidityDoesNotOverchargeDownstreamFill() public {
        _openMaker(users.maker1, BOUNDARY, MAKER_2_TICK_UPPER, HONEST_LIQUIDITY);
        _openMaker(users.maker2, NARROW_TICK_LOWER, BOUNDARY, DUST_LIQUIDITY);

        _assertTwoSegmentBuyFee(DUST_LIQUIDITY, HONEST_LIQUIDITY);
    }

    /// @dev The zero-for-one path has the opposite tick-boundary convention from a buy. The rate still switches
    /// when the narrow range stops filling, including when the swap descends through its initialized lower tick.
    function test_openTaker_JitLiquidityDoesNotDiscountDownstreamSell() public {
        uint160 lowerSqrt = TickMath.getSqrtPriceAtTick(NARROW_TICK_LOWER);
        updateBeacon(indexInsideTick(NARROW_TICK_LOWER));

        perp = _createPerp(dynamicFees);
        _openMaker(users.maker1, MAKER_2_TICK_LOWER, MAKER_2_TICK_UPPER, HONEST_LIQUIDITY);
        _openMaker(users.maker2, NARROW_TICK_LOWER, BOUNDARY, JIT_LIQUIDITY);

        (, uint160 beforeSqrt,,) = perp.poolState();
        uint256 takerId = _openTaker(users.taker2, TAKER_2_MARGIN, -TAKER_SIZE);
        (int24 endingTick, uint160 endingSqrt,,) = perp.poolState();
        assertLt(endingTick, NARROW_TICK_LOWER, "trade must leave the starting range");

        uint256 firstVolume =
            SqrtPriceMath.getAmount1Delta(beforeSqrt, lowerSqrt, HONEST_LIQUIDITY + JIT_LIQUIDITY, false);
        uint256 secondVolume = SqrtPriceMath.getAmount1Delta(lowerSqrt, endingSqrt, HONEST_LIQUIDITY, false);
        Position memory taker = perp.positions(takerId);
        assertEq(firstVolume + secondVolume, taker.delta.amount1().abs(), "segment volumes match pool quote");

        (,, uint24 firstRate) = dynamicFees.fees(HONEST_LIQUIDITY + JIT_LIQUIDITY, PricePair(0, 0), PricePair(0, 0));
        (,, uint24 secondRate) = dynamicFees.fees(HONEST_LIQUIDITY, PricePair(0, 0), PricePair(0, 0));
        uint256 expectedFee = firstVolume.fullMulDivUp(firstRate, E6) + secondVolume.fullMulDivUp(secondRate, E6);
        assertEq(TAKER_2_MARGIN - taker.margin, expectedFee, "LP fees follow fill liquidity");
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

    // Helpers

    /// @dev A perp with the default modules except `_fees`, at the current index and protocol fee.
    function _createPerp(IFees _fees) internal returns (Perp) {
        Modules memory m = modules;
        m.fees = _fees;
        return createPerp(m);
    }

    /// @dev Opens a long that crosses BOUNDARY and asserts each segment pays the LP fee quoted for the liquidity
    /// that filled it: `firstLiquidity` below BOUNDARY and `secondLiquidity` above it.
    function _assertTwoSegmentBuyFee(uint128 firstLiquidity, uint128 secondLiquidity) internal {
        (, uint160 startingSqrt,,) = perp.poolState();
        uint256 takerId = _openTaker(users.taker1, TAKER_1_MARGIN, TAKER_SIZE);
        (int24 endingTick, uint160 endingSqrt,,) = perp.poolState();
        assertGe(endingTick, BOUNDARY, "trade must leave the starting range");

        uint160 boundarySqrt = TickMath.getSqrtPriceAtTick(BOUNDARY);
        uint256 firstVolume = SqrtPriceMath.getAmount1Delta(startingSqrt, boundarySqrt, firstLiquidity, true);
        uint256 secondVolume = SqrtPriceMath.getAmount1Delta(boundarySqrt, endingSqrt, secondLiquidity, true);
        Position memory taker = perp.positions(takerId);
        assertEq(firstVolume + secondVolume, taker.delta.amount1().abs(), "segment volumes match pool quote");

        (,, uint24 firstRate) = dynamicFees.fees(firstLiquidity, PricePair(0, 0), PricePair(0, 0));
        (,, uint24 secondRate) = dynamicFees.fees(secondLiquidity, PricePair(0, 0), PricePair(0, 0));
        uint256 expectedFee = firstVolume.fullMulDivUp(firstRate, E6) + secondVolume.fullMulDivUp(secondRate, E6);
        assertEq(TAKER_1_MARGIN - taker.margin, expectedFee, "LP fees follow fill liquidity");
    }

    function _openMaker(address holder, int24 lower, int24 upper, uint128 liquidity) internal {
        openMaker(makerParams(holder, MAKER_MARGIN, lower, upper, liquidity));
    }

    /// @dev Opens a taker with no fee cap, so the fee charged is what the test measures.
    function _openTaker(address holder, uint128 margin, int256 perpDelta) internal returns (uint256) {
        return openTaker(takerParams(holder, margin, perpDelta, type(uint256).max));
    }
}
