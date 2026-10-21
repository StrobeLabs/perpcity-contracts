// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {FeesTestBase} from "../../utils/FeesTestBase.sol";
import {Fees as DynamicFees} from "src/modules/Fees.sol";
import {PricePair} from "src/libraries/Structs.sol";
import {E6, Q96, WAD, MAX_PROTOCOL_FEE} from "src/libraries/Constants.sol";
import {Ownable} from "solady/src/auth/Ownable.sol";
import {Vm} from "forge-std/Vm.sol";

contract FeesTest is FeesTestBase {
    bytes32 internal constant SWAP_FEES_SET_TOPIC = keccak256("SwapFeesSet(uint24,uint24)");
    bytes32 internal constant LP_FEE_CONFIG_SET_TOPIC =
        keccak256("LpFeeConfigSet((uint24,uint24,uint128,uint24,uint24))");

    // Reverts

    function test_constructor_Reverts_WhenModuleFeesExceed99Percent() public {
        vm.expectRevert(DynamicFees.SwapFeesTooHigh.selector);
        new DynamicFees(
            users.owner,
            0,
            0,
            DynamicFees.LpFeeConfig(uint24(E6 - MAX_PROTOCOL_FEE + 1), uint24(E6 - MAX_PROTOCOL_FEE + 1), 1, 0, E6),
            TARGET_UTILIZATION,
            SLOPE_BEFORE_TARGET,
            SLOPE_AFTER_TARGET,
            0
        );
    }

    function _lpConfigHash(DynamicFees target) internal view returns (bytes32) {
        (uint24 startFee, uint24 targetFee, uint128 decay, uint24 volatilityScaler, uint24 maxFeeMultiplier) =
            target.lpFeeConfig();
        return keccak256(abi.encode(startFee, targetFee, decay, volatilityScaler, maxFeeMultiplier));
    }

    function test_setLpFeeConfig_Reverts_InvalidConfiguration() public {
        vm.expectRevert(DynamicFees.TargetFeeAboveStartFee.selector);
        vm.prank(users.owner);
        fees.setLpFeeConfig(DynamicFees.LpFeeConfig(1, 2, 1, 0, E6));

        vm.expectRevert(DynamicFees.LiquidityDecayZero.selector);
        vm.prank(users.owner);
        fees.setLpFeeConfig(DynamicFees.LpFeeConfig(1, 1, 0, 0, E6));

        vm.expectRevert(DynamicFees.MaxFeeMultiplierTooLow.selector);
        vm.prank(users.owner);
        fees.setLpFeeConfig(DynamicFees.LpFeeConfig(1, 1, 1, 0, E6 - 1));

        vm.expectRevert(DynamicFees.SwapFeesTooHigh.selector);
        vm.prank(users.owner);
        fees.setLpFeeConfig(DynamicFees.LpFeeConfig(E6, E6, 1, 0, E6));
    }

    function test_setUtilFeeCurve_Reverts_WhenUnauthorized() public {
        vm.prank(users.attacker);
        vm.expectRevert(Ownable.Unauthorized.selector);
        fees.setUtilFeeCurve(TARGET_UTILIZATION, SLOPE_BEFORE_TARGET, SLOPE_AFTER_TARGET);
    }

    function test_setUtilFeeCurve_Reverts_ForInvalidTarget() public {
        vm.expectRevert(DynamicFees.InvalidTargetUtilization.selector);
        vm.prank(users.owner);
        fees.setUtilFeeCurve(0, SLOPE_BEFORE_TARGET, SLOPE_AFTER_TARGET);

        vm.expectRevert(DynamicFees.InvalidTargetUtilization.selector);
        vm.prank(users.owner);
        fees.setUtilFeeCurve(WAD, SLOPE_BEFORE_TARGET, SLOPE_AFTER_TARGET);
    }

    function test_setUtilFeeCurve_Reverts_WhenPostTargetSlopeIsLower() public {
        vm.expectRevert(DynamicFees.PostTargetSlopeTooLow.selector);
        vm.prank(users.owner);
        fees.setUtilFeeCurve(TARGET_UTILIZATION, SLOPE_AFTER_TARGET, SLOPE_BEFORE_TARGET);
    }

    function test_setUtilFeeCurve_Reverts_WhenMaximumFeeIsTooHigh() public {
        vm.expectRevert(DynamicFees.MaxUtilFeeTooHigh.selector);
        vm.prank(users.owner);
        fees.setUtilFeeCurve(TARGET_UTILIZATION, 0, 6e18);
    }

    function test_setLiqFee_Reverts_AboveMaximum() public {
        vm.expectRevert(DynamicFees.LiqFeeTooHigh.selector);
        vm.prank(users.owner);
        fees.setLiqFee(uint24(E6 + 1));
    }

    function test_setSwapFees_Reverts_FractionalLpCapExceedsBoundary() public {
        vm.prank(users.owner);
        fees.setSwapFees(0, 0);
        vm.prank(users.owner);
        fees.setLpFeeConfig(DynamicFees.LpFeeConfig(1, 1, 1, 0, E6 + 1));
        vm.expectRevert(DynamicFees.SwapFeesTooHigh.selector);
        vm.prank(users.owner);
        fees.setSwapFees(uint24(E6 - MAX_PROTOCOL_FEE - 1), 0);
    }

    function test_setSwapFees_Reverts_Unauthorized() public {
        vm.expectRevert(Ownable.Unauthorized.selector);
        vm.prank(users.attacker);
        fees.setSwapFees(C_FEE + 1, INS_FEE);
    }

    function test_setLpFeeConfig_Reverts_Unauthorized() public {
        vm.expectRevert(Ownable.Unauthorized.selector);
        vm.prank(users.attacker);
        fees.setLpFeeConfig(
            DynamicFees.LpFeeConfig(START_FEE, TARGET_FEE, LIQUIDITY_DECAY + 1, VOLATILITY_SCALER, MAX_FEE_MULTIPLIER)
        );
    }

    function test_setLiqFee_Reverts_Unauthorized() public {
        vm.expectRevert(Ownable.Unauthorized.selector);
        vm.prank(users.attacker);
        fees.setLiqFee(0);
    }

    // Happy paths

    function test_maxSwapFee_DeployCurveCapsLpAtStartTimesMultiplier() public {
        DynamicFees deployed = new DynamicFees(
            users.owner,
            100,
            1000,
            DynamicFees.LpFeeConfig({
                startFee: 5000,
                targetFee: 100,
                liquidityDecay: 15_000_000,
                volatilityScaler: 200_000,
                maxFeeMultiplier: 1_500_000
            }),
            0.8e18,
            0.0125e18,
            0.45e18,
            5000
        );

        // 0.01% creator + 0.10% insurance + 0.50% start × 1.5 = 0.86%. Protocol fee is not included.
        assertEq(deployed.maxSwapFee(), 8600);

        (,, uint24 lpFee) =
            deployed.fees(type(uint128).max, PricePair({ammPrice: 1, index: 1}), PricePair({ammPrice: 1, index: 1}));
        assertLt(lpFee, 5000, "deep zero-vol book charges less than the start fee");
    }

    function test_lpFee_UsesExactDownsideVolatilityAtHalf() public {
        uint24 baseFee = 1_000;
        uint24 volatilityScaler = 1_000;
        DynamicFees exactFees = new DynamicFees(
            users.owner,
            0,
            0,
            DynamicFees.LpFeeConfig(baseFee, baseFee, 1, volatilityScaler, 10e6),
            TARGET_UTILIZATION,
            SLOPE_BEFORE_TARGET,
            SLOPE_AFTER_TARGET,
            0
        );

        uint128 ema = uint128(100 * Q96 - 1);
        (,, uint24 halfDown) = exactFees.fees(0, PricePair(uint128(50 * Q96), 0), PricePair(ema, 0));
        assertEq(halfDown, 1_250, "50% downside deviation");
    }

    function test_constructor_acceptsModuleFeesAt99PercentBoundary() public {
        DynamicFees deployed = new DynamicFees(
            users.owner,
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

    function test_setSwapFees_UpdatesAndEmitsOnlyCreatorAndInsuranceFees() public {
        uint24 newCFee = C_FEE + 1;
        uint24 newInsFee = INS_FEE + 1;
        bytes32 lpConfigBefore = _lpConfigHash(fees);

        vm.recordLogs();
        vm.prank(users.owner);
        fees.setSwapFees(newCFee, newInsFee);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(fees.cFee(), newCFee, "creator fee not updated");
        assertEq(fees.insFee(), newInsFee, "insurance fee not updated");
        assertEq(_lpConfigHash(fees), lpConfigBefore, "LP configuration changed");
        assertEq(logs.length, 1, "unexpected setter event count");
        assertEq(logs[0].emitter, address(fees), "unexpected event emitter");
        assertEq(logs[0].topics[0], SWAP_FEES_SET_TOPIC, "unexpected setter event");
        assertEq(logs[0].data, abi.encode(newCFee, newInsFee));
    }

    function test_setLpFeeConfig_UpdatesAndEmitsOnlyLpConfiguration() public {
        DynamicFees.LpFeeConfig memory newConfig =
            DynamicFees.LpFeeConfig(START_FEE, TARGET_FEE, LIQUIDITY_DECAY + 1, VOLATILITY_SCALER, MAX_FEE_MULTIPLIER);
        uint24 cFeeBefore = fees.cFee();
        uint24 insFeeBefore = fees.insFee();

        vm.recordLogs();
        vm.prank(users.owner);
        fees.setLpFeeConfig(newConfig);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(fees.cFee(), cFeeBefore, "creator fee changed");
        assertEq(fees.insFee(), insFeeBefore, "insurance fee changed");
        assertEq(_lpConfigHash(fees), keccak256(abi.encode(newConfig)), "LP configuration not updated");
        assertEq(logs.length, 1, "unexpected setter event count");
        assertEq(logs[0].emitter, address(fees), "unexpected event emitter");
        assertEq(logs[0].topics[0], LP_FEE_CONFIG_SET_TOPIC, "unexpected setter event");
        assertEq(logs[0].data, abi.encode(newConfig));
    }

    function test_constructor_InitializesConfigurationAndEvents() public {
        DynamicFees.LpFeeConfig memory config =
            DynamicFees.LpFeeConfig(START_FEE, TARGET_FEE, LIQUIDITY_DECAY, VOLATILITY_SCALER, MAX_FEE_MULTIPLIER);
        vm.expectEmit();
        emit DynamicFees.SwapFeesSet(C_FEE, INS_FEE);
        vm.expectEmit();
        emit DynamicFees.LpFeeConfigSet(config);
        DynamicFees deployed = _deployFees();
        assertEq(deployed.owner(), users.owner);
        assertEq(deployed.cFee(), C_FEE);
        assertEq(deployed.insFee(), INS_FEE);
        assertEq(_lpConfigHash(deployed), keccak256(abi.encode(config)));
        assertEq(deployed.targetUtilization(), TARGET_UTILIZATION);
        assertEq(deployed.slopeBeforeTarget(), SLOPE_BEFORE_TARGET);
        assertEq(deployed.slopeAfterTarget(), SLOPE_AFTER_TARGET);
        assertEq(deployed.liqFee(), 0.01e6);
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
        vm.prank(users.owner);
        fees.setUtilFeeCurve(newTarget, newSlopeBefore, newSlopeAfter);

        assertEq(fees.targetUtilization(), newTarget, "target not updated");
        assertEq(fees.slopeBeforeTarget(), newSlopeBefore, "pre-target slope not updated");
        assertEq(fees.slopeAfterTarget(), newSlopeAfter, "post-target slope not updated");

        (uint64 targetFee, uint64 fullFee) = _utilFees(0.9e6, 1e6);
        assertEq(targetFee, 0.018e18, "updated fee at target");
        assertEq(fullFee, 0.038e18, "updated fee at full utilization");
    }

    function test_setLiqFee_AcceptsMaximum() public {
        vm.expectEmit(address(fees));
        emit DynamicFees.LiqFeeSet(uint24(E6));
        vm.prank(users.owner);
        fees.setLiqFee(uint24(E6));
        assertEq(fees.liqFee(), E6);
    }

    function test_setUtilFeeCurve_AcceptsMaximumAndEqualSlopes() public {
        vm.prank(users.owner);
        fees.setUtilFeeCurve(TARGET_UTILIZATION, WAD, WAD);
        (uint64 longFee, uint64 shortFee) = fees.utilFees(E6, E6);
        assertEq(longFee, WAD);
        assertEq(shortFee, WAD);
    }

    function test_setSwapFees_RoundsFractionalLpCapUpAtBoundary() public {
        vm.prank(users.owner);
        fees.setSwapFees(0, 0);
        vm.prank(users.owner);
        fees.setLpFeeConfig(DynamicFees.LpFeeConfig(1, 1, 1, 0, E6 + 1));
        assertEq(fees.maxSwapFee(), 2, "fractional LP cap rounds up");
        uint24 creatorFee = uint24(E6 - MAX_PROTOCOL_FEE - 2);
        vm.prank(users.owner);
        fees.setSwapFees(creatorFee, 0);
        assertEq(fees.maxSwapFee(), E6 - MAX_PROTOCOL_FEE);
    }
}
