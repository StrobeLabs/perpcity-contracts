// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { Ownable } from "solady/src/auth/Ownable.sol";
import { E6, MAX_PROTOCOL_FEE, Q96, WAD } from "src/libraries/Constants.sol";
import { PricePair } from "src/libraries/Structs.sol";
import { Fees } from "src/modules/Fees.sol";

import { Defaults } from "../../utils/Defaults.sol";

contract FeesTest is Defaults {
    // the target utilization in the E6 units `utilFees` takes
    uint256 internal constant TARGET_UTILIZATION_E6 = TARGET_UTILIZATION * E6 / WAD;

    Fees internal fees;

    function setUp() public {
        createUsers();
        fees = deployDynamicFees();
    }

    // Reverts

    function test_constructor_Reverts_SwapFeesTooHigh() public {
        vm.expectRevert(Fees.SwapFeesTooHigh.selector);
        new Fees(
            users.owner,
            0,
            0,
            Fees.LpFeeConfig(uint24(E6 - MAX_PROTOCOL_FEE + 1), uint24(E6 - MAX_PROTOCOL_FEE + 1), 1, 0, E6),
            TARGET_UTILIZATION,
            SLOPE_BEFORE_TARGET,
            SLOPE_AFTER_TARGET,
            0
        );
    }

    function test_setLpFeeConfig_Reverts_InvalidConfiguration() public {
        vm.expectRevert(Fees.TargetFeeAboveStartFee.selector);
        vm.prank(users.owner);
        fees.setLpFeeConfig(Fees.LpFeeConfig(1, 2, 1, 0, E6));

        vm.expectRevert(Fees.LiquidityDecayZero.selector);
        vm.prank(users.owner);
        fees.setLpFeeConfig(Fees.LpFeeConfig(1, 1, 0, 0, E6));

        vm.expectRevert(Fees.MaxFeeMultiplierTooLow.selector);
        vm.prank(users.owner);
        fees.setLpFeeConfig(Fees.LpFeeConfig(1, 1, 1, 0, E6 - 1));

        vm.expectRevert(Fees.SwapFeesTooHigh.selector);
        vm.prank(users.owner);
        fees.setLpFeeConfig(Fees.LpFeeConfig(E6, E6, 1, 0, E6));
    }

    function test_setLpFeeConfig_Reverts_Unauthorized() public {
        vm.expectRevert(Ownable.Unauthorized.selector);
        vm.prank(users.attacker);
        fees.setLpFeeConfig(
            Fees.LpFeeConfig(LP_FEE, TARGET_LP_FEE, LIQUIDITY_DECAY + 1, VOLATILITY_SCALER, MAX_FEE_MULTIPLIER)
        );
    }

    function test_setUtilFeeCurve_Reverts_Unauthorized() public {
        vm.prank(users.attacker);
        vm.expectRevert(Ownable.Unauthorized.selector);
        fees.setUtilFeeCurve(TARGET_UTILIZATION, SLOPE_BEFORE_TARGET, SLOPE_AFTER_TARGET);
    }

    function test_setUtilFeeCurve_Reverts_InvalidTargetUtilization() public {
        vm.expectRevert(Fees.InvalidTargetUtilization.selector);
        vm.prank(users.owner);
        fees.setUtilFeeCurve(0, SLOPE_BEFORE_TARGET, SLOPE_AFTER_TARGET);

        vm.expectRevert(Fees.InvalidTargetUtilization.selector);
        vm.prank(users.owner);
        fees.setUtilFeeCurve(WAD, SLOPE_BEFORE_TARGET, SLOPE_AFTER_TARGET);
    }

    function test_setUtilFeeCurve_Reverts_PostTargetSlopeTooLow() public {
        vm.expectRevert(Fees.PostTargetSlopeTooLow.selector);
        vm.prank(users.owner);
        fees.setUtilFeeCurve(TARGET_UTILIZATION, SLOPE_AFTER_TARGET, SLOPE_BEFORE_TARGET);
    }

    function test_setUtilFeeCurve_Reverts_MaxUtilFeeTooHigh() public {
        vm.expectRevert(Fees.MaxUtilFeeTooHigh.selector);
        vm.prank(users.owner);
        fees.setUtilFeeCurve(TARGET_UTILIZATION, 0, 6e18);
    }

    function test_setLiqFee_Reverts_LiqFeeTooHigh() public {
        vm.expectRevert(Fees.LiqFeeTooHigh.selector);
        vm.prank(users.owner);
        fees.setLiqFee(uint24(E6 + 1));
    }

    function test_setLiqFee_Reverts_Unauthorized() public {
        vm.expectRevert(Ownable.Unauthorized.selector);
        vm.prank(users.attacker);
        fees.setLiqFee(0);
    }

    /// @dev A fractional LP cap rounds up, so a creator fee one atom below the boundary already exceeds it.
    function test_setSwapFees_Reverts_SwapFeesTooHigh() public {
        vm.prank(users.owner);
        fees.setSwapFees(0, 0);
        vm.prank(users.owner);
        fees.setLpFeeConfig(Fees.LpFeeConfig(1, 1, 1, 0, E6 + 1));
        vm.expectRevert(Fees.SwapFeesTooHigh.selector);
        vm.prank(users.owner);
        fees.setSwapFees(uint24(E6 - MAX_PROTOCOL_FEE - 1), 0);
    }

    function test_setSwapFees_Reverts_Unauthorized() public {
        vm.expectRevert(Ownable.Unauthorized.selector);
        vm.prank(users.attacker);
        fees.setSwapFees(C_FEE + 1, INS_FEE);
    }

    // Happy paths

    function test_constructor_InitializesConfigurationAndEvents() public {
        Fees.LpFeeConfig memory config =
            Fees.LpFeeConfig(LP_FEE, TARGET_LP_FEE, LIQUIDITY_DECAY, VOLATILITY_SCALER, MAX_FEE_MULTIPLIER);
        vm.expectEmit();
        emit Fees.SwapFeesSet(C_FEE, INS_FEE);
        vm.expectEmit();
        emit Fees.LpFeeConfigSet(config);
        Fees deployed = deployDynamicFees();
        assertEq(deployed.owner(), users.owner);
        assertEq(deployed.cFee(), C_FEE);
        assertEq(deployed.insFee(), INS_FEE);
        assertEq(_lpConfigHash(deployed), keccak256(abi.encode(config)));
        assertEq(deployed.targetUtilization(), TARGET_UTILIZATION);
        assertEq(deployed.slopeBeforeTarget(), SLOPE_BEFORE_TARGET);
        assertEq(deployed.slopeAfterTarget(), SLOPE_AFTER_TARGET);
        assertEq(deployed.liqFee(), LIQ_FEE);
    }

    function test_constructor_AcceptsModuleFeesAt99PercentBoundary() public {
        Fees deployed = new Fees(
            users.owner,
            0,
            0,
            Fees.LpFeeConfig(uint24(E6 - MAX_PROTOCOL_FEE), uint24(E6 - MAX_PROTOCOL_FEE), 1, 0, E6),
            TARGET_UTILIZATION,
            SLOPE_BEFORE_TARGET,
            SLOPE_AFTER_TARGET,
            0
        );

        (,, uint24 lpFee) = deployed.fees(0, PricePair(1, 0), PricePair(1, 0));
        assertEq(uint256(lpFee) + MAX_PROTOCOL_FEE, E6, "aggregate boundary changed");
    }

    function test_maxSwapFee_DeployCurveCapsLpAtStartTimesMultiplier() public {
        Fees deployed = deployProductionFees();

        // 0.01% creator + 0.10% insurance + 0.50% start × 1.5 = 0.86%. Protocol fee is not included.
        assertEq(
            deployed.maxSwapFee(),
            uint256(C_FEE) + INS_FEE + uint256(PRODUCTION_LP_FEE) * PRODUCTION_MAX_FEE_MULTIPLIER / E6
        );

        (,, uint24 lpFee) =
            deployed.fees(type(uint128).max, PricePair({ ammPrice: 1, index: 1 }), PricePair({ ammPrice: 1, index: 1 }));
        assertLt(lpFee, PRODUCTION_LP_FEE, "deep zero-vol book charges less than the start fee");
    }

    function test_fees_LpFeeUsesExactDownsideVolatilityAtHalf() public {
        uint24 baseFee = 1000;
        uint24 volatilityScaler = 1000;
        Fees exactFees = new Fees(
            users.owner,
            0,
            0,
            Fees.LpFeeConfig(baseFee, baseFee, 1, volatilityScaler, 10e6),
            TARGET_UTILIZATION,
            SLOPE_BEFORE_TARGET,
            SLOPE_AFTER_TARGET,
            0
        );

        uint128 ema = uint128(100 * Q96 - 1);
        (,, uint24 halfDown) = exactFees.fees(0, PricePair(uint128(50 * Q96), 0), PricePair(ema, 0));
        assertEq(halfDown, 1250, "50% downside deviation");
    }

    function test_setSwapFees_UpdatesAndEmitsOnlyCreatorAndInsuranceFees() public {
        uint24 newCFee = C_FEE + 1;
        uint24 newInsFee = INS_FEE + 1;
        bytes32 lpConfigBefore = _lpConfigHash(fees);
        bytes32 utilBefore = _utilConfigHash();
        uint24 liqBefore = fees.liqFee();

        vm.expectEmit(address(fees));
        emit Fees.SwapFeesSet(newCFee, newInsFee);
        vm.expectEmit(false, false, false, false, address(fees), 0);
        emit Fees.LpFeeConfigSet(Fees.LpFeeConfig(0, 0, 0, 0, 0));
        vm.prank(users.owner);
        fees.setSwapFees(newCFee, newInsFee);

        assertEq(fees.cFee(), newCFee, "creator fee not updated");
        assertEq(fees.insFee(), newInsFee, "insurance fee not updated");
        assertEq(_lpConfigHash(fees), lpConfigBefore, "LP configuration changed");
        assertEq(_utilConfigHash(), utilBefore, "swap setter changed utilization curve");
        assertEq(fees.liqFee(), liqBefore, "swap setter changed liquidation fee");
    }

    function test_setLpFeeConfig_UpdatesAndEmitsOnlyLpConfiguration() public {
        Fees.LpFeeConfig memory newConfig =
            Fees.LpFeeConfig(LP_FEE, TARGET_LP_FEE, LIQUIDITY_DECAY + 1, VOLATILITY_SCALER, MAX_FEE_MULTIPLIER);
        uint24 cFeeBefore = fees.cFee();
        uint24 insFeeBefore = fees.insFee();
        bytes32 utilBefore = _utilConfigHash();
        uint24 liqBefore = fees.liqFee();

        vm.expectEmit(address(fees));
        emit Fees.LpFeeConfigSet(newConfig);
        vm.expectEmit(false, false, false, false, address(fees), 0);
        emit Fees.SwapFeesSet(0, 0);
        vm.prank(users.owner);
        fees.setLpFeeConfig(newConfig);

        assertEq(fees.cFee(), cFeeBefore, "creator fee changed");
        assertEq(fees.insFee(), insFeeBefore, "insurance fee changed");
        assertEq(_lpConfigHash(fees), keccak256(abi.encode(newConfig)), "LP configuration not updated");
        assertEq(_utilConfigHash(), utilBefore, "LP setter changed utilization curve");
        assertEq(fees.liqFee(), liqBefore, "LP setter changed liquidation fee");
    }

    function test_setSwapFees_RoundsFractionalLpCapUpAtBoundary() public {
        vm.prank(users.owner);
        fees.setSwapFees(0, 0);
        vm.prank(users.owner);
        fees.setLpFeeConfig(Fees.LpFeeConfig(1, 1, 1, 0, E6 + 1));
        assertEq(fees.maxSwapFee(), 2, "fractional LP cap rounds up");
        uint24 creatorFee = uint24(E6 - MAX_PROTOCOL_FEE - 2);
        vm.prank(users.owner);
        fees.setSwapFees(creatorFee, 0);
        assertEq(fees.maxSwapFee(), E6 - MAX_PROTOCOL_FEE);
    }

    function test_setLiqFee_AcceptsMaximum() public {
        bytes32 swapBefore = _swapQuoteHash();
        bytes32 lpBefore = _lpConfigHash(fees);
        bytes32 utilBefore = _utilConfigHash();
        vm.expectEmit(address(fees));
        emit Fees.LiqFeeSet(uint24(E6));
        vm.prank(users.owner);
        fees.setLiqFee(uint24(E6));
        assertEq(fees.liqFee(), E6);
        assertEq(_swapQuoteHash(), swapBefore, "liquidation setter changed swap quotes");
        assertEq(_lpConfigHash(fees), lpBefore, "liquidation setter changed LP configuration");
        assertEq(_utilConfigHash(), utilBefore, "liquidation setter changed utilization curve");
    }

    function test_utilFees_ExactValues() public view {
        (uint64 zero,) = fees.utilFees(0, 0);
        (uint64 below,) = fees.utilFees(TARGET_UTILIZATION_E6 / 2, 0);
        (uint64 target,) = fees.utilFees(TARGET_UTILIZATION_E6, 0);
        (uint64 above,) = fees.utilFees(0.9e6, 0);
        (uint64 full,) = fees.utilFees(E6, 0);

        assertEq(zero, 0, "fee at zero");
        assertEq(below, 0.005e18, "fee below target");
        assertEq(target, 0.01e18, "fee at target");
        assertEq(above, 0.055e18, "fee above target");
        assertEq(full, 0.1e18, "fee at full utilization");
    }

    function test_utilFees_IsContinuousAtTarget() public view {
        (uint64 justBelow,) = fees.utilFees(TARGET_UTILIZATION_E6 - 1, 0);
        (uint64 atTarget,) = fees.utilFees(TARGET_UTILIZATION_E6, 0);
        (uint64 justAbove,) = fees.utilFees(TARGET_UTILIZATION_E6 + 1, 0);

        assertEq(atTarget - justBelow, SLOPE_BEFORE_TARGET / E6, "unexpected pre-target increment");
        assertEq(justAbove - atTarget, SLOPE_AFTER_TARGET / E6, "unexpected post-target increment");
    }

    function test_utilFees_ClampsAbove100Percent() public view {
        (uint64 fullFee,) = fees.utilFees(E6, 0);
        (uint64 aboveFullFee, uint64 sentinelFee) = fees.utilFees(E6 + 1, type(uint24).max);
        (uint64 maxInputFee,) = fees.utilFees(type(uint256).max, 0);

        assertEq(aboveFullFee, fullFee, "fee above full utilization");
        assertEq(sentinelFee, fullFee, "zero-capacity sentinel fee");
        assertEq(maxInputFee, fullFee, "maximum input fee");
    }

    function test_setUtilFeeCurve_UpdatesCurve() public {
        uint256 newTarget = 0.9e18;
        uint256 newSlopeBefore = 0.02e18;
        uint256 newSlopeAfter = 0.2e18;
        bytes32 swapBefore = _swapQuoteHash();
        bytes32 lpBefore = _lpConfigHash(fees);
        uint24 liqBefore = fees.liqFee();

        vm.expectEmit(address(fees));
        emit Fees.UtilFeeCurveSet(newTarget, newSlopeBefore, newSlopeAfter);
        vm.prank(users.owner);
        fees.setUtilFeeCurve(newTarget, newSlopeBefore, newSlopeAfter);

        assertEq(fees.targetUtilization(), newTarget, "target not updated");
        assertEq(fees.slopeBeforeTarget(), newSlopeBefore, "pre-target slope not updated");
        assertEq(fees.slopeAfterTarget(), newSlopeAfter, "post-target slope not updated");

        (uint64 targetFee, uint64 fullFee) = fees.utilFees(newTarget * E6 / WAD, E6);
        assertEq(targetFee, 0.018e18, "updated fee at target");
        assertEq(fullFee, 0.038e18, "updated fee at full utilization");
        assertEq(_swapQuoteHash(), swapBefore, "utilization setter changed swap quotes");
        assertEq(_lpConfigHash(fees), lpBefore, "utilization setter changed LP configuration");
        assertEq(fees.liqFee(), liqBefore, "utilization setter changed liquidation fee");
    }

    function test_setters_FollowCurrentOwner() public {
        Fees.LpFeeConfig memory config =
            Fees.LpFeeConfig(LP_FEE, TARGET_LP_FEE, LIQUIDITY_DECAY + 1, VOLATILITY_SCALER, MAX_FEE_MULTIPLIER);
        bytes32 swapBefore = _swapQuoteHash();
        bytes32 utilBefore = _utilConfigHash();
        vm.prank(users.owner);
        fees.transferOwnership(users.perpOwner);
        assertEq(_swapQuoteHash(), swapBefore, "ownership changed swap quotes");
        assertEq(_utilConfigHash(), utilBefore, "ownership changed utilization curve");

        vm.startPrank(users.owner);
        vm.expectRevert(Ownable.Unauthorized.selector);
        fees.setSwapFees(C_FEE + 1, INS_FEE);
        vm.expectRevert(Ownable.Unauthorized.selector);
        fees.setLpFeeConfig(config);
        vm.expectRevert(Ownable.Unauthorized.selector);
        fees.setUtilFeeCurve(TARGET_UTILIZATION, SLOPE_BEFORE_TARGET, SLOPE_AFTER_TARGET);
        vm.expectRevert(Ownable.Unauthorized.selector);
        fees.setLiqFee(0);
        vm.stopPrank();
        assertEq(_swapQuoteHash(), swapBefore, "rejected former owner changed swap quotes");
        assertEq(_utilConfigHash(), utilBefore, "rejected former owner changed utilization curve");

        vm.startPrank(users.perpOwner);
        fees.setSwapFees(C_FEE + 1, INS_FEE);
        fees.setLpFeeConfig(config);
        fees.setUtilFeeCurve(TARGET_UTILIZATION, WAD, WAD);
        fees.setLiqFee(0);
        vm.stopPrank();
        assertEq(fees.cFee(), C_FEE + 1);
        assertEq(_lpConfigHash(fees), keccak256(abi.encode(config)));
        (uint64 full,) = fees.utilFees(E6, 0);
        assertEq(full, WAD);
        assertEq(fees.liqFee(), 0);
    }

    function test_setUtilFeeCurve_AcceptsMaximumAndEqualSlopes() public {
        vm.prank(users.owner);
        fees.setUtilFeeCurve(TARGET_UTILIZATION, WAD, WAD);
        (uint64 longFee, uint64 shortFee) = fees.utilFees(E6, E6);
        assertEq(longFee, WAD);
        assertEq(shortFee, WAD);
    }

    // Helpers

    function _swapQuoteHash() internal view returns (bytes32) {
        (uint24 creator, uint24 insurance, uint24 lp) = fees.fees(
            LIQUIDITY_DECAY,
            PricePair(uint128(110 * Q96), uint128(100 * Q96)),
            PricePair(uint128(100 * Q96), uint128(100 * Q96))
        );
        return keccak256(abi.encode(creator, insurance, lp));
    }

    function _utilConfigHash() internal view returns (bytes32) {
        (uint64 longFee, uint64 shortFee) = fees.utilFees(TARGET_UTILIZATION_E6, E6);
        return keccak256(
            abi.encode(fees.targetUtilization(), fees.slopeBeforeTarget(), fees.slopeAfterTarget(), longFee, shortFee)
        );
    }

    function _lpConfigHash(Fees target) internal view returns (bytes32) {
        (uint24 startFee, uint24 targetFee, uint128 decay, uint24 volatilityScaler, uint24 maxFeeMultiplier) =
            target.lpFeeConfig();
        return keccak256(abi.encode(startFee, targetFee, decay, volatilityScaler, maxFeeMultiplier));
    }
}
