// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {TakerActionExpected} from "../../utils/TakerActionExpected.sol";
import {Base} from "../../Base.sol";
import {Perp} from "src/Perp.sol";
import {Fees} from "src/modules/Fees.sol";
import {IFees} from "src/interfaces/modules/IFees.sol";
import {FixedPointMathLib} from "solady/src/utils/FixedPointMathLib.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";

import {IPerp} from "src/interfaces/IPerp.sol";

import {FlatFees} from "../../utils/PerpTestModules.sol";
import {Errors} from "src/libraries/Errors.sol";
import "src/libraries/Constants.sol";
import "src/libraries/Structs.sol";

contract LiquidityBasedNonLpFees is IFees {
    function fees(uint128 liquidity, PricePair memory, PricePair memory)
        external
        pure
        returns (uint24 creatorFee, uint24 insuranceFee, uint24 lpFee)
    {
        if (liquidity > 335e6) return (1000, 2000, 0);
        return (3000, 4000, 0);
    }

    function liqFee() external pure returns (uint24) {
        return 0;
    }

    function maxSwapFee() external pure returns (uint256) {
        return 7000;
    }

    function utilFees(uint256, uint256) external pure returns (uint64, uint64) {
        return (0, 0);
    }
}

contract UnsafeDownstreamFees is IFees {
    function fees(uint128 liquidity, PricePair memory, PricePair memory)
        external
        pure
        returns (uint24 creatorFee, uint24 insuranceFee, uint24 lpFee)
    {
        if (liquidity > 335e6) return (0, 0, 0);
        return (1, 0, uint24(E6));
    }

    function liqFee() external pure returns (uint24) {
        return 0;
    }

    function maxSwapFee() external pure returns (uint256) {
        return E6 + 1;
    }

    function utilFees(uint256, uint256) external pure returns (uint64, uint64) {
        return (0, 0);
    }
}

contract DynamicSwapFeesTest is Base {
    using FixedPointMathLib for *;

    int24 internal constant BOUNDARY = 39150;
    uint128 internal constant HONEST_LIQUIDITY = 335e6;
    uint128 internal constant JIT_LIQUIDITY = 5 * HONEST_LIQUIDITY;
    uint128 internal constant DUST_LIQUIDITY = 1e6;
    uint128 internal constant MAKER_MARGIN = 1_000e6;
    uint128 internal constant TAKER_MARGIN = 10e6;
    int256 internal constant TAKER_SIZE = 0.2e6;

    Fees internal dynamicFees;

    function setUp() public override {
        super.setUp();

        vm.prank(users.owner);
        protocolFeeManager.setProtocolFee(0);
        dynamicFees = new Fees(
            users.owner, 0, 0, Fees.LpFeeConfig(5000, 100, HONEST_LIQUIDITY, 0, E6), 0.8e18, 0.0125e18, 0.45e18, 0
        );
        updateBeacon(indexInsideTick(BOUNDARY - 1));
        perp = _createPerp(dynamicFees);
    }

    // Reverts

    /// @dev A safe starting quote cannot authorize an over-100% fee in a later liquidity regime.
    function test_openTaker_Reverts_DownstreamSegmentExceedsAggregateFeeBound() public {
        perp = _createPerp(new UnsafeDownstreamFees());
        _openMaker(users.maker1, 36870, 40950, HONEST_LIQUIDITY);
        _openMaker(users.maker2, BOUNDARY - 30, BOUNDARY, JIT_LIQUIDITY);

        vm.prank(users.taker1);
        vm.expectRevert(Errors.AggregateSwapFeesTooHigh.selector);
        perp.openTaker(
            OpenTakerParams({
                holder: users.taker1,
                margin: TAKER_MARGIN,
                perpDelta: TAKER_SIZE,
                amt1Limit: MAX_AMT1_IN,
                maxTotalFee: type(uint256).max,
                deadline: EXPIRE_AFTER
            })
        );
    }

    function test_swapFees_Reverts_WhenProtocolFeeExceedsRemainingRateBudget() public {
        vm.prank(users.owner);
        protocolFeeManager.setProtocolFee(2);
        perp = _createPerp(new FlatFees(uint24(E6 - 1), 0, 0, 0, 0, 0));
        _openMaker(users.maker1, 36870, 40950, HONEST_LIQUIDITY);
        vm.expectRevert(Errors.AggregateSwapFeesTooHigh.selector);
        vm.prank(users.taker1);
        perp.openTaker(OpenTakerParams(users.taker1, 100e6, TAKER_SIZE, MAX_AMT1_IN, type(uint256).max, EXPIRE_AFTER));
    }

    // Happy paths

    function test_swapFees_AcceptsExactly100PercentAggregateRate() public {
        vm.prank(users.owner);
        protocolFeeManager.setProtocolFee(1);
        perp = _createPerp(new FlatFees(uint24(E6 - 1), 0, 0, 0, 0, 0));
        _openMaker(users.maker1, 36870, 40950, HONEST_LIQUIDITY);
        SwapResult memory expected = TakerActionExpected.swap(perp, TAKER_SIZE, 36870, 40950, 1, uint24(E6 - 1), 0, 0);
        uint256 quote = expected.delta.amount1().abs();
        vm.expectEmit(address(perp));
        emit IPerp.TakerOpened(perp.nextPosId(), users.taker1, 100e6, expected, 0);
        vm.prank(users.taker1);
        uint256 id = perp.openTaker(
            OpenTakerParams(users.taker1, 100e6, TAKER_SIZE, quote, uint256(expected.totalFeeAmt), EXPIRE_AFTER)
        );

        assertEq(perp.positions(id).margin, 100e6 - expected.feeFundFeeAmt);
        assertEq(perp.feeFund().creatorFees, expected.creatorFeeAmt);
        assertEq(perp.feeFund().protocolFees, expected.protocolFeeAmt);
        assertEq(perp.feeFund().insurance, 0);
    }

    /// @dev A narrow, high-liquidity range fills little volume before the honest range takes over. The honest
    /// fill must use the fee quoted for its own active liquidity, not the JIT-inflated starting liquidity.
    function test_jitLiquidityDoesNotDiscountDownstreamFill() public {
        _openMaker(users.maker1, 36870, 40950, HONEST_LIQUIDITY);
        _openMaker(users.maker2, BOUNDARY - 30, BOUNDARY, JIT_LIQUIDITY);

        _assertTwoSegmentBuyFee(HONEST_LIQUIDITY + JIT_LIQUIDITY, HONEST_LIQUIDITY);
    }

    /// @dev A dust range fills little volume before the downstream maker takes over. Its high starting rate
    /// must not be charged on the downstream maker's much larger fill.
    function test_dustLiquidityDoesNotOverchargeDownstreamFill() public {
        _openMaker(users.maker1, BOUNDARY, 40950, HONEST_LIQUIDITY);
        _openMaker(users.maker2, BOUNDARY - 30, BOUNDARY, DUST_LIQUIDITY);

        _assertTwoSegmentBuyFee(DUST_LIQUIDITY, HONEST_LIQUIDITY);
    }

    /// @dev The zero-for-one path has the opposite tick-boundary convention from a buy. The rate still switches
    /// when the narrow range stops filling, including when the swap descends through its initialized lower tick.
    function test_jitLiquidityDoesNotDiscountDownstreamSell() public {
        uint160 lowerSqrt = TickMath.getSqrtPriceAtTick(BOUNDARY - 30);
        updateBeacon(indexInsideTick(BOUNDARY - 30));

        perp = _createPerp(dynamicFees);
        _openMaker(users.maker1, 36870, 40950, HONEST_LIQUIDITY);
        _openMaker(users.maker2, BOUNDARY - 30, BOUNDARY, JIT_LIQUIDITY);

        (, uint160 beforeSqrt,,) = perp.poolState();
        uint256 takerId = _openTaker(-TAKER_SIZE);
        (int24 endingTick, uint160 endingSqrt,,) = perp.poolState();
        assertLt(endingTick, BOUNDARY - 30, "trade must leave the starting range");

        uint256 firstVolume =
            SqrtPriceMath.getAmount1Delta(beforeSqrt, lowerSqrt, HONEST_LIQUIDITY + JIT_LIQUIDITY, false);
        uint256 secondVolume = SqrtPriceMath.getAmount1Delta(lowerSqrt, endingSqrt, HONEST_LIQUIDITY, false);
        Position memory taker = position(perp, takerId);
        assertEq(firstVolume + secondVolume, taker.delta.amount1().abs(), "segment volumes match pool quote");

        (,, uint24 firstRate) = dynamicFees.fees(HONEST_LIQUIDITY + JIT_LIQUIDITY, PricePair(0, 0), PricePair(0, 0));
        (,, uint24 secondRate) = dynamicFees.fees(HONEST_LIQUIDITY, PricePair(0, 0), PricePair(0, 0));
        uint256 expectedFee = firstVolume.fullMulDivUp(firstRate, E6) + secondVolume.fullMulDivUp(secondRate, E6);
        assertEq(TAKER_MARGIN - taker.margin, expectedFee, "LP fees follow fill liquidity");
    }

    /// @dev The module interface permits every swap-fee rate to depend on active liquidity. Creator and insurance
    /// amounts use the same segment volumes but round once over the complete swap, preserving flat-rate behavior.
    function test_dynamicCreatorAndInsuranceFeesFollowFillVolume() public {
        perp = _createPerp(new LiquidityBasedNonLpFees());
        _openMaker(users.maker1, 36870, 40950, HONEST_LIQUIDITY);
        _openMaker(users.maker2, BOUNDARY - 30, BOUNDARY, JIT_LIQUIDITY);

        (, uint160 startingSqrt,,) = perp.poolState();
        uint256 takerId = _openTaker(TAKER_SIZE);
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
            TAKER_MARGIN - position(perp, takerId).margin,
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

    /// @dev A forced close has no owner-supplied maxTotalFee. It must still charge the fee for the liquidity
    /// that filled each segment, so a liquidator's narrow range cannot discount the downstream maker's fill.
    function _assertTwoSegmentBuyFee(uint128 firstLiquidity, uint128 secondLiquidity) internal {
        (, uint160 startingSqrt,,) = perp.poolState();
        uint256 takerId = _openTaker(TAKER_SIZE);
        (int24 endingTick, uint160 endingSqrt,,) = perp.poolState();
        assertGe(endingTick, BOUNDARY, "trade must leave the starting range");

        uint160 boundarySqrt = TickMath.getSqrtPriceAtTick(BOUNDARY);
        uint256 firstVolume = SqrtPriceMath.getAmount1Delta(startingSqrt, boundarySqrt, firstLiquidity, true);
        uint256 secondVolume = SqrtPriceMath.getAmount1Delta(boundarySqrt, endingSqrt, secondLiquidity, true);
        Position memory taker = position(perp, takerId);
        assertEq(firstVolume + secondVolume, taker.delta.amount1().abs(), "segment volumes match pool quote");

        (,, uint24 firstRate) = dynamicFees.fees(firstLiquidity, PricePair(0, 0), PricePair(0, 0));
        (,, uint24 secondRate) = dynamicFees.fees(secondLiquidity, PricePair(0, 0), PricePair(0, 0));
        uint256 expectedFee = firstVolume.fullMulDivUp(firstRate, E6) + secondVolume.fullMulDivUp(secondRate, E6);
        assertEq(TAKER_MARGIN - taker.margin, expectedFee, "LP fees follow fill liquidity");
    }

    function _openMaker(address holder, int24 lower, int24 upper, uint128 liquidity) internal {
        openMaker(makerParams(holder, MAKER_MARGIN, lower, upper, liquidity));
    }

    function _openTaker(int256 perpDelta) internal returns (uint256 posId) {
        return _openTakerAs(perpDelta, TAKER_MARGIN, users.taker1);
    }

    function _openTakerAs(int256 perpDelta, uint128 margin, address holder) internal returns (uint256 posId) {
        return openTaker(takerParams(holder, margin, perpDelta, type(uint256).max));
    }
}
