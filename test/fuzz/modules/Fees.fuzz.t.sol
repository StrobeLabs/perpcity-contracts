// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {Fees} from "../../mocks/Fees.sol";
import {Fees as DynamicFees} from "../../../src/modules/Fees.sol";
import {PricePair} from "../../../src/libraries/Structs.sol";
import {E6, WAD, MAX_PROTOCOL_FEE} from "../../../src/libraries/Constants.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";
import {Vm} from "forge-std/Vm.sol";

contract FeesFuzzTest is Test {
    Fees internal fees;

    function setUp() public {
        fees = new Fees();
    }

    function testFuzz_fees_returnsConstants(uint128 liquidity, uint128 spot, uint128 ema) public view {
        (uint24 cFee, uint24 insFee, uint24 lpFee) = fees.fees(liquidity, PricePair(spot, 0), PricePair(ema, 0));
        assertEq(cFee, fees.CREATOR_FEE());
        assertEq(insFee, fees.INSURANCE_FEE());
        assertEq(lpFee, fees.LP_FEE());
    }

    function testFuzz_utilFees_independentOfUtilization(uint256 longUtil, uint256 shortUtil) public view {
        (uint64 longFee, uint64 shortFee) = fees.utilFees(longUtil, shortUtil);
        assertEq(longFee, fees.UTIL_FEE_PER_DAY(), "long util fee changed");
        assertEq(shortFee, fees.UTIL_FEE_PER_DAY(), "short util fee changed");
    }

    function testFuzz_liqFee_constant(uint8 _seed) public view {
        _seed;
        assertEq(fees.liqFee(), fees.LIQ_FEE());
    }

    function testFuzz_fees_documentedValues(uint8 _seed) public view {
        _seed;
        assertEq(fees.CREATOR_FEE(), 0.0001e6, "creator fee drift");
        assertEq(fees.INSURANCE_FEE(), 0.001e6, "insurance fee drift");
        assertEq(fees.LP_FEE(), 0.01e6, "lp fee drift");
        assertEq(fees.LIQ_FEE(), 0.01e6, "liq fee drift");
        assertEq(fees.UTIL_FEE_PER_DAY(), 0.01e18, "util fee drift");
    }
}

contract DynamicFeesFuzzTest is Test {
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
    bytes32 internal constant SWAP_FEES_SET_TOPIC = keccak256("SwapFeesSet(uint24,uint24)");
    bytes32 internal constant LP_FEE_CONFIG_SET_TOPIC =
        keccak256("LpFeeConfigSet((uint24,uint24,uint128,uint24,uint24))");

    /// @dev AMM prices are X96-scaled and pool-bounded to [1e-6 * 2^96, 1e6 * 2^96], roughly [7.9e22, 7.9e34].
    uint128 internal constant MIN_PRICE = 7.9e22;
    uint128 internal constant MAX_PRICE = 7.9e34;

    DynamicFees internal fees;

    function setUp() public {
        fees = _deployFees();
    }

    function _deployFees() internal returns (DynamicFees deployed) {
        deployed = new DynamicFees(
            address(this),
            C_FEE,
            INS_FEE,
            DynamicFees.LpFeeConfig(START_FEE, TARGET_FEE, LIQUIDITY_DECAY, VOLATILITY_SCALER, MAX_FEE_MULTIPLIER),
            TARGET_UTILIZATION,
            SLOPE_BEFORE_TARGET,
            SLOPE_AFTER_TARGET,
            0.01e6
        );
    }

    function _lpConfigHash(DynamicFees target) internal view returns (bytes32) {
        (uint24 startFee, uint24 targetFee, uint128 decay, uint24 volatilityScaler, uint24 maxFeeMultiplier) =
            target.lpFeeConfig();
        return keccak256(abi.encode(startFee, targetFee, decay, volatilityScaler, maxFeeMultiplier));
    }

    function _countLogs(Vm.Log[] memory logs, address emitter, bytes32 topic) internal pure returns (uint256 count) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == emitter && logs[i].topics[0] == topic) ++count;
        }
    }

    function _lpFee(uint128 liquidity, uint128 spot, uint128 ema) internal view returns (uint24 lpFee) {
        (,, lpFee) = fees.fees(liquidity, PricePair(spot, 0), PricePair(ema, 0));
    }

    function _utilFees(uint256 longUtilization, uint256 shortUtilization)
        internal
        view
        returns (uint64 longFee, uint64 shortFee)
    {
        return fees.utilFees(longUtilization, shortUtilization);
    }

    function _expectedUtilFee(uint256 utilization) internal pure returns (uint256) {
        utilization = (utilization > E6 ? E6 : utilization) * 1e12;
        if (utilization <= TARGET_UTILIZATION) return utilization * SLOPE_BEFORE_TARGET / WAD;
        return
            TARGET_UTILIZATION * SLOPE_BEFORE_TARGET / WAD + (utilization - TARGET_UTILIZATION) * SLOPE_AFTER_TARGET
                / WAD;
    }

    /// @dev With no volatility, the fee starts at startFee, decays toward targetFee, and hits the midpoint at
    /// liquidity == liquidityDecay.
    function testFuzz_lpFee_liquidityDecay(uint128 liquidity, uint128 price) public view {
        price = uint128(bound(price, MIN_PRICE, MAX_PRICE));

        uint24 lpFee = _lpFee(liquidity, price, price);
        assertLe(lpFee, START_FEE, "fee above start fee");
        assertGe(lpFee, TARGET_FEE, "fee below target fee");

        assertEq(_lpFee(0, price, price), START_FEE, "fee at zero liquidity");
        assertEq(
            _lpFee(LIQUIDITY_DECAY, price, price),
            TARGET_FEE + (START_FEE - TARGET_FEE) / 2,
            "fee at the decay midpoint"
        );
    }

    function testFuzz_lpFee_decreasesWithLiquidity(uint128 liqA, uint128 liqB, uint128 price) public view {
        price = uint128(bound(price, MIN_PRICE, MAX_PRICE));
        if (liqA > liqB) (liqA, liqB) = (liqB, liqA);
        assertGe(_lpFee(liqA, price, price), _lpFee(liqB, price, price), "fee increased with liquidity");
    }

    function testFuzz_lpFee_increasesWithVolatility(uint128 liquidity, uint128 spot, uint128 ema) public view {
        spot = uint128(bound(spot, MIN_PRICE, MAX_PRICE));
        ema = uint128(bound(ema, MIN_PRICE, MAX_PRICE));
        assertGe(_lpFee(liquidity, spot, ema), _lpFee(liquidity, ema, ema), "volatility lowered the fee");
    }

    function testFuzz_lpFee_neverExceedsCap(uint128 liquidity, uint128 spot, uint128 ema) public view {
        spot = uint128(bound(spot, MIN_PRICE, MAX_PRICE));
        ema = uint128(bound(ema, MIN_PRICE, MAX_PRICE));
        uint256 baseFee = _lpFee(liquidity, ema, ema);
        uint256 maxFee = baseFee * MAX_FEE_MULTIPLIER / E6;
        uint24 lpFee = _lpFee(liquidity, spot, ema);
        assertLe(lpFee, maxFee, "fee above the volatility cap");
        assertLe(uint256(C_FEE) + INS_FEE + lpFee + MAX_PROTOCOL_FEE, E6, "aggregate swap fee above 100%");
    }

    function testFuzz_setSwapFees_revertsAboveBound(uint24 cFee, uint24 insFee) public {
        uint256 maxLpFee = uint256(START_FEE) * MAX_FEE_MULTIPLIER / E6;
        uint256 maxModuleFee = E6 - MAX_PROTOCOL_FEE;
        cFee = uint24(bound(cFee, 0, maxModuleFee));
        insFee = uint24(bound(insFee, maxModuleFee - maxLpFee < cFee ? 0 : maxModuleFee - maxLpFee - cFee + 1, E6));

        vm.expectRevert(DynamicFees.SwapFeesTooHigh.selector);
        fees.setSwapFees(cFee, insFee);
    }

    function test_constructor_acceptsModuleFeesAt99PercentBoundary() public {
        DynamicFees deployed = new DynamicFees(
            address(this),
            0,
            0,
            DynamicFees.LpFeeConfig(uint24(E6 - MAX_PROTOCOL_FEE), uint24(E6 - MAX_PROTOCOL_FEE), 1, 0, E6),
            TARGET_UTILIZATION,
            SLOPE_BEFORE_TARGET,
            SLOPE_AFTER_TARGET,
            0
        );

        (,, uint24 lpFee) = deployed.fees(0, PricePair(1, 0), PricePair(1, 0));
        assertEq(uint256(lpFee) + MAX_PROTOCOL_FEE, E6, "aggregate boundary changed");
    }

    function test_constructor_revertsWhenModuleFeesExceed99Percent() public {
        vm.expectRevert(DynamicFees.SwapFeesTooHigh.selector);
        new DynamicFees(
            address(this),
            0,
            0,
            DynamicFees.LpFeeConfig(uint24(E6 - MAX_PROTOCOL_FEE + 1), uint24(E6 - MAX_PROTOCOL_FEE + 1), 1, 0, E6),
            TARGET_UTILIZATION,
            SLOPE_BEFORE_TARGET,
            SLOPE_AFTER_TARGET,
            0
        );
    }

    function test_setSwapFees_UpdatesAndEmitsOnlyCreatorAndInsuranceFees() public {
        uint24 newCFee = C_FEE + 1;
        uint24 newInsFee = INS_FEE + 1;
        bytes32 lpConfigBefore = _lpConfigHash(fees);

        vm.recordLogs();
        fees.setSwapFees(newCFee, newInsFee);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(fees.cFee(), newCFee, "creator fee not updated");
        assertEq(fees.insFee(), newInsFee, "insurance fee not updated");
        assertEq(_lpConfigHash(fees), lpConfigBefore, "LP configuration changed");
        assertEq(logs.length, 1, "unexpected setter event count");
        assertEq(logs[0].emitter, address(fees), "unexpected event emitter");
        assertEq(logs[0].topics[0], SWAP_FEES_SET_TOPIC, "unexpected setter event");
    }

    function test_setLpFeeConfig_UpdatesAndEmitsOnlyLpConfiguration() public {
        DynamicFees.LpFeeConfig memory newConfig =
            DynamicFees.LpFeeConfig(START_FEE, TARGET_FEE, LIQUIDITY_DECAY + 1, VOLATILITY_SCALER, MAX_FEE_MULTIPLIER);
        uint24 cFeeBefore = fees.cFee();
        uint24 insFeeBefore = fees.insFee();

        vm.recordLogs();
        fees.setLpFeeConfig(newConfig);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(fees.cFee(), cFeeBefore, "creator fee changed");
        assertEq(fees.insFee(), insFeeBefore, "insurance fee changed");
        assertEq(_lpConfigHash(fees), keccak256(abi.encode(newConfig)), "LP configuration not updated");
        assertEq(logs.length, 1, "unexpected setter event count");
        assertEq(logs[0].emitter, address(fees), "unexpected event emitter");
        assertEq(logs[0].topics[0], LP_FEE_CONFIG_SET_TOPIC, "unexpected setter event");
    }

    function test_constructor_EmitsBothSwapFeeConfigurationEvents() public {
        vm.recordLogs();
        DynamicFees deployed = _deployFees();
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(_countLogs(logs, address(deployed), SWAP_FEES_SET_TOPIC), 1, "missing swap-fee initialization event");
        assertEq(
            _countLogs(logs, address(deployed), LP_FEE_CONFIG_SET_TOPIC), 1, "missing LP-config initialization event"
        );
    }

    function test_setLpFeeConfig_PreservesStructuralAndCombinedValidation() public {
        vm.expectRevert(DynamicFees.TargetFeeAboveStartFee.selector);
        fees.setLpFeeConfig(DynamicFees.LpFeeConfig(1, 2, 1, 0, E6));

        vm.expectRevert(DynamicFees.LiquidityDecayZero.selector);
        fees.setLpFeeConfig(DynamicFees.LpFeeConfig(1, 1, 0, 0, E6));

        vm.expectRevert(DynamicFees.MaxFeeMultiplierTooLow.selector);
        fees.setLpFeeConfig(DynamicFees.LpFeeConfig(1, 1, 1, 0, E6 - 1));

        vm.expectRevert(DynamicFees.SwapFeesTooHigh.selector);
        fees.setLpFeeConfig(DynamicFees.LpFeeConfig(E6, E6, 1, 0, E6));
    }

    function test_utilFee_exactValues() public view {
        (uint64 zero,) = _utilFees(0, 0);
        (uint64 below,) = _utilFees(0.4e6, 0);
        (uint64 target,) = _utilFees(0.8e6, 0);
        (uint64 above,) = _utilFees(0.9e6, 0);
        (uint64 full,) = _utilFees(1e6, 0);

        assertEq(zero, 0, "fee at zero");
        assertEq(below, 0.005e18, "fee below target");
        assertEq(target, 0.01e18, "fee at target");
        assertEq(above, 0.055e18, "fee above target");
        assertEq(full, 0.1e18, "fee at full utilization");
    }

    function test_utilFee_isContinuousAtTarget() public view {
        (uint64 justBelow,) = _utilFees(0.8e6 - 1, 0);
        (uint64 atTarget,) = _utilFees(0.8e6, 0);
        (uint64 justAbove,) = _utilFees(0.8e6 + 1, 0);

        assertEq(atTarget - justBelow, SLOPE_BEFORE_TARGET / E6, "unexpected pre-target increment");
        assertEq(justAbove - atTarget, SLOPE_AFTER_TARGET / E6, "unexpected post-target increment");
    }

    function testFuzz_utilFee_matchesCurveAndSidesAreIndependent(uint256 longUtil, uint256 shortUtil) public view {
        (uint64 longFee, uint64 shortFee) = _utilFees(longUtil, shortUtil);
        assertEq(longFee, _expectedUtilFee(longUtil), "incorrect long fee");
        assertEq(shortFee, _expectedUtilFee(shortUtil), "incorrect short fee");
    }

    function testFuzz_utilFee_monotonicallyIncreases(uint256 utilA, uint256 utilB) public view {
        utilA = bound(utilA, 0, E6);
        utilB = bound(utilB, 0, E6);
        if (utilA > utilB) (utilA, utilB) = (utilB, utilA);

        (uint64 feeA, uint64 feeB) = _utilFees(utilA, utilB);
        assertLe(feeA, feeB, "utilization fee decreased");
        assertLe(feeB, WAD, "utilization fee above 100%");
    }

    function test_utilFee_clampsAbove100Percent() public view {
        (uint64 fullFee,) = _utilFees(E6, 0);
        (uint64 aboveFullFee, uint64 sentinelFee) = _utilFees(E6 + 1, type(uint24).max);
        (uint64 maxInputFee,) = _utilFees(type(uint256).max, 0);

        assertEq(aboveFullFee, fullFee, "fee above full utilization");
        assertEq(sentinelFee, fullFee, "zero-capacity sentinel fee");
        assertEq(maxInputFee, fullFee, "maximum input fee");
    }

    function test_setUtilFeeCurve_updatesCurve() public {
        uint256 newTarget = 0.9e18;
        uint256 newSlopeBefore = 0.02e18;
        uint256 newSlopeAfter = 0.2e18;

        vm.expectEmit(true, true, true, true);
        emit DynamicFees.UtilFeeCurveSet(newTarget, newSlopeBefore, newSlopeAfter);
        fees.setUtilFeeCurve(newTarget, newSlopeBefore, newSlopeAfter);

        assertEq(fees.targetUtilization(), newTarget, "target not updated");
        assertEq(fees.slopeBeforeTarget(), newSlopeBefore, "pre-target slope not updated");
        assertEq(fees.slopeAfterTarget(), newSlopeAfter, "post-target slope not updated");

        (uint64 targetFee, uint64 fullFee) = _utilFees(0.9e6, 1e6);
        assertEq(targetFee, 0.018e18, "updated fee at target");
        assertEq(fullFee, 0.038e18, "updated fee at full utilization");
    }

    function test_setUtilFeeCurve_revertsWhenUnauthorized() public {
        vm.prank(address(1));
        vm.expectRevert(Ownable.Unauthorized.selector);
        fees.setUtilFeeCurve(TARGET_UTILIZATION, SLOPE_BEFORE_TARGET, SLOPE_AFTER_TARGET);
    }

    function test_setUtilFeeCurve_revertsForInvalidTarget() public {
        vm.expectRevert(DynamicFees.InvalidTargetUtilization.selector);
        fees.setUtilFeeCurve(0, SLOPE_BEFORE_TARGET, SLOPE_AFTER_TARGET);

        vm.expectRevert(DynamicFees.InvalidTargetUtilization.selector);
        fees.setUtilFeeCurve(WAD, SLOPE_BEFORE_TARGET, SLOPE_AFTER_TARGET);
    }

    function test_setUtilFeeCurve_revertsWhenPostTargetSlopeIsLower() public {
        vm.expectRevert(DynamicFees.PostTargetSlopeTooLow.selector);
        fees.setUtilFeeCurve(TARGET_UTILIZATION, SLOPE_AFTER_TARGET, SLOPE_BEFORE_TARGET);
    }

    function test_setUtilFeeCurve_revertsWhenMaximumFeeIsTooHighAndPreservesConfig() public {
        vm.expectRevert(DynamicFees.MaxUtilFeeTooHigh.selector);
        fees.setUtilFeeCurve(TARGET_UTILIZATION, 0, 6e18);

        assertEq(fees.targetUtilization(), TARGET_UTILIZATION, "target changed after revert");
        assertEq(fees.slopeBeforeTarget(), SLOPE_BEFORE_TARGET, "pre-target slope changed after revert");
        assertEq(fees.slopeAfterTarget(), SLOPE_AFTER_TARGET, "post-target slope changed after revert");
    }
}
