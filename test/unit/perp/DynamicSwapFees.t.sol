// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {IPerp} from "src/interfaces/IPerp.sol";
import {Perp} from "src/Perp.sol";
import {Fees} from "src/modules/Fees.sol";
import {IFees} from "src/interfaces/modules/IFees.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Vm} from "forge-std/Vm.sol";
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
    using SafeTransferLib for address;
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

        vm.prank(CORE_OWNER);
        PROTOCOL_FEE_MANAGER.setProtocolFee(0);
        dynamicFees = new Fees(
            CORE_OWNER, 0, 0, Fees.LpFeeConfig(5000, 100, HONEST_LIQUIDITY, 0, E6), 0.8e18, 0.0125e18, 0.45e18, 0
        );
        modules.fees = dynamicFees;

        uint160 lowerSqrt = TickMath.getSqrtPriceAtTick(BOUNDARY - 1);
        uint160 upperSqrt = TickMath.getSqrtPriceAtTick(BOUNDARY);
        uint160 startingSqrt = lowerSqrt + (upperSqrt - lowerSqrt) / 2;
        updateBeacon(uint256(startingSqrt).fullMulDiv(startingSqrt, Q96));
    }

    /// @dev A narrow, high-liquidity range fills little volume before the honest range takes over. The honest
    /// fill must use the fee quoted for its own active liquidity, not the JIT-inflated starting liquidity.
    function test_jitLiquidityDoesNotDiscountDownstreamFill() public {
        Perp perp = _createMarket("jit-fees");
        _openMaker(perp, MAKER_1_OPENER, MAKER_1_HOLDER, 36870, 40950, HONEST_LIQUIDITY);
        _openMaker(perp, MAKER_2_OPENER, MAKER_2_HOLDER, BOUNDARY - 30, BOUNDARY, JIT_LIQUIDITY);

        _assertTwoSegmentBuyFee(perp, HONEST_LIQUIDITY + JIT_LIQUIDITY, HONEST_LIQUIDITY);
    }

    /// @dev A dust range fills little volume before the downstream maker takes over. Its high starting rate
    /// must not be charged on the downstream maker's much larger fill.
    function test_dustLiquidityDoesNotOverchargeDownstreamFill() public {
        Perp perp = _createMarket("dust-fees");
        _openMaker(perp, MAKER_1_OPENER, MAKER_1_HOLDER, BOUNDARY, 40950, HONEST_LIQUIDITY);
        _openMaker(perp, MAKER_2_OPENER, MAKER_2_HOLDER, BOUNDARY - 30, BOUNDARY, DUST_LIQUIDITY);

        _assertTwoSegmentBuyFee(perp, DUST_LIQUIDITY, HONEST_LIQUIDITY);
    }

    /// @dev The zero-for-one path has the opposite tick-boundary convention from a buy. The rate still switches
    /// when the narrow range stops filling, including when the swap descends through its initialized lower tick.
    function test_jitLiquidityDoesNotDiscountDownstreamSell() public {
        uint160 lowerSqrt = TickMath.getSqrtPriceAtTick(BOUNDARY - 30);
        uint160 upperSqrt = TickMath.getSqrtPriceAtTick(BOUNDARY - 29);
        uint160 startingSqrt = lowerSqrt + (upperSqrt - lowerSqrt) / 2;
        updateBeacon(uint256(startingSqrt).fullMulDiv(startingSqrt, Q96));

        Perp perp = _createMarket("jit-sell-fees");
        _openMaker(perp, MAKER_1_OPENER, MAKER_1_HOLDER, 36870, 40950, HONEST_LIQUIDITY);
        _openMaker(perp, MAKER_2_OPENER, MAKER_2_HOLDER, BOUNDARY - 30, BOUNDARY, JIT_LIQUIDITY);

        (, uint160 beforeSqrt,,) = perp.poolState();
        uint256 takerId = _openTaker(perp, -TAKER_SIZE);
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
        modules.fees = new LiquidityBasedNonLpFees();
        Perp perp = _createMarket("non-lp-fees");
        _openMaker(perp, MAKER_1_OPENER, MAKER_1_HOLDER, 36870, 40950, HONEST_LIQUIDITY);
        _openMaker(perp, MAKER_2_OPENER, MAKER_2_HOLDER, BOUNDARY - 30, BOUNDARY, JIT_LIQUIDITY);

        (, uint160 startingSqrt,,) = perp.poolState();
        uint256 takerId = _openTaker(perp, TAKER_SIZE);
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

    /// @dev A safe starting quote cannot authorize an over-100% fee in a later liquidity regime.
    function test_revertsWhenDownstreamSegmentExceedsAggregateFeeBound() public {
        modules.fees = new UnsafeDownstreamFees();
        Perp perp = _createMarket("unsafe-fees");
        _openMaker(perp, MAKER_1_OPENER, MAKER_1_HOLDER, 36870, 40950, HONEST_LIQUIDITY);
        _openMaker(perp, MAKER_2_OPENER, MAKER_2_HOLDER, BOUNDARY - 30, BOUNDARY, JIT_LIQUIDITY);

        deal(USDC, TAKER_1_OPENER, TAKER_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_MARGIN);
        vm.expectRevert(Errors.AggregateSwapFeesTooHigh.selector);
        perp.openTaker(
            OpenTakerParams({
                holder: TAKER_1_HOLDER,
                margin: TAKER_MARGIN,
                perpDelta: TAKER_SIZE,
                amt1Limit: MAX_AMT1_IN,
                maxTotalFee: type(uint256).max,
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();
    }

    /// @dev A forced close has no owner-supplied maxTotalFee. It must still charge the fee for the liquidity
    /// that filled each segment, so a liquidator's narrow range cannot discount the downstream maker's fill.
    function test_liquidateTaker_UsesFillLiquidityForLpFee() public {
        Perp perp = _createMarket("forced-fees");
        _openMaker(perp, MAKER_1_OPENER, MAKER_1_HOLDER, 36870, 40950, HONEST_LIQUIDITY);
        _openMaker(perp, MAKER_2_OPENER, MAKER_2_HOLDER, BOUNDARY - 30, BOUNDARY, JIT_LIQUIDITY);

        int256 liquidationSize = 1e6;
        uint256 victim = _openTakerAs(perp, -liquidationSize, 7e6, TAKER_1_OPENER, TAKER_1_HOLDER);
        _openTakerAs(perp, liquidationSize, TAKER_MARGIN, TAKER_2_OPENER, TAKER_2_HOLDER);
        updateBeacon(INITIAL_INDEX * 12 / 10);

        (, uint160 startingSqrt,,) = perp.poolState();
        vm.recordLogs();
        vm.prank(LIQUIDATOR);
        perp.liquidateTaker(victim, LIQUIDATION_FEE_RECIPIENT, uint128(uint256(liquidationSize)));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        SwapResult memory sr;
        bool found;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(perp) && logs[i].topics[0] == IPerp.TakerClosed.selector) {
                (, sr,,,,) = abi.decode(logs[i].data, (int128, SwapResult, int256, uint256, BalanceDelta, uint128));
                found = true;
                break;
            }
        }
        assertTrue(found, "forced close emits swap result");

        (int24 endingTick, uint160 endingSqrt,,) = perp.poolState();
        assertGe(endingTick, BOUNDARY, "forced buy must leave JIT range");
        uint160 boundarySqrt = TickMath.getSqrtPriceAtTick(BOUNDARY);
        uint256 firstVolume =
            SqrtPriceMath.getAmount1Delta(startingSqrt, boundarySqrt, HONEST_LIQUIDITY + JIT_LIQUIDITY, true);
        uint256 secondVolume = SqrtPriceMath.getAmount1Delta(boundarySqrt, endingSqrt, HONEST_LIQUIDITY, true);
        assertEq(firstVolume + secondVolume, sr.delta.amount1().abs(), "forced close segment volumes match quote");

        (,, uint24 firstRate) = dynamicFees.fees(HONEST_LIQUIDITY + JIT_LIQUIDITY, PricePair(0, 0), PricePair(0, 0));
        (,, uint24 secondRate) = dynamicFees.fees(HONEST_LIQUIDITY, PricePair(0, 0), PricePair(0, 0));
        uint256 expectedFee = firstVolume.fullMulDivUp(firstRate, E6) + secondVolume.fullMulDivUp(secondRate, E6);
        assertEq(sr.lpFeeAmt, expectedFee, "forced close LP fees follow fill liquidity");
    }

    function _assertTwoSegmentBuyFee(Perp perp, uint128 firstLiquidity, uint128 secondLiquidity) internal {
        (, uint160 startingSqrt,,) = perp.poolState();
        uint256 takerId = _openTaker(perp, TAKER_SIZE);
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

    function _createMarket(bytes32 salt) internal returns (Perp perp) {
        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, salt, openWithdrawalConfig()
            )
        );
    }

    function _openMaker(Perp perp, address opener, address holder, int24 lower, int24 upper, uint128 liquidity)
        internal
    {
        deal(USDC, opener, MAKER_MARGIN);
        vm.startPrank(opener);
        USDC.safeApprove(address(perp), MAKER_MARGIN);
        perp.openMaker(
            OpenMakerParams({
                holder: holder,
                margin: MAKER_MARGIN,
                tickLower: lower,
                tickUpper: upper,
                liquidity: liquidity,
                maxAmt0In: MAX_AMT0_IN,
                maxAmt1In: MAX_AMT1_IN,
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();
    }

    function _openTaker(Perp perp, int256 perpDelta) internal returns (uint256 posId) {
        return _openTakerAs(perp, perpDelta, TAKER_MARGIN, TAKER_1_OPENER, TAKER_1_HOLDER);
    }

    function _openTakerAs(Perp perp, int256 perpDelta, uint128 margin, address opener, address holder)
        internal
        returns (uint256 posId)
    {
        deal(USDC, opener, margin);
        vm.startPrank(opener);
        USDC.safeApprove(address(perp), margin);
        posId = perp.openTaker(
            OpenTakerParams({
                holder: holder,
                margin: margin,
                perpDelta: perpDelta,
                amt1Limit: perpDelta > 0 ? MAX_AMT1_IN : MIN_AMT1_OUT,
                maxTotalFee: type(uint256).max,
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();
    }
}
