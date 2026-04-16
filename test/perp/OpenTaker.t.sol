// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../Base.sol";
import {Perp} from "../../src/Perp.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {USDC, MIN_OPENING_MARGIN, E6} from "../../src/libraries/Constants.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import "../../src/libraries/Errors.sol";
import "../../src/libraries/SharedStructs.sol";
import {IFees} from "../../src/interfaces/modules/IFees.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {IModuleRegistry} from "../../src/interfaces/IModuleRegistry.sol";
import {FlatMarginRatios, RejectingPriceImpact} from "../utils/PerpTestModules.sol";

contract OpenTakerTest is Base {
    using FixedPointMathLib for *;

    function test_openTaker_long_success() public {
        (, Perp perp, PoolId poolId) = deployBeaconAndPerp();
        openMaker(perp);

        (, IFees storedFees,,,,) = perp.modules();
        (uint24 creatorFee, uint24 insuranceFee, uint24 lpFee) = storedFees.fees();
        // uint256 protocolFee = perp.PROTOCOL_FEE_MANAGER().protocolFee();

        deal(USDC, OPEN_TAKER_CALLER, TAKER_MARGIN);
        vm.startPrank(OPEN_TAKER_CALLER);
        SafeTransferLib.safeApprove(USDC, address(perp), TAKER_MARGIN);
        uint256 posId = perp.openTaker(
            OpenTakerParams({
                holder: TAKER_HOLDER, margin: TAKER_MARGIN, perpDelta: TAKER_LONG_PERP_DELTA, amt1Limit: MAX_AMT1_IN
            })
        );
        vm.stopPrank();

        Position memory pos = position(perp, posId);
        assertEq(perp.ownerOf(posId), TAKER_HOLDER);
        assertEq(pos.margin, 9769478);
        assertEq(pos.delta.amount0(), TAKER_LONG_PERP_DELTA);
        assertEq(pos.delta.amount1(), -20582152);
        assertEq(pos.lastCumlFundingX96, 0);
        assertEq(pos.liqMarginRatio, 0.05e6);

        Taker memory details = takerDetails(perp, posId);
        assertEq(details.lastLongUtilPaymentsX96, 0);
        assertEq(details.lastShortUtilPaymentsX96, 0);

        (uint160 sqrtPriceX96, int24 tick,,) = StateLibrary.getSlot0(poolManager, poolId);
        assertEq(sqrtPriceX96, 576534569906639578368723150862);
        assertEq(tick, 39696);

        (uint80 insurance, uint80 creatorFees, uint80 protocolFees) = perp.feeFund();
        uint256 volume = uint256(pos.delta.amount1().abs());
        uint256 expectedCreatorFee = volume.fullMulDivUp(creatorFee, E6);
        uint256 expectedInsuranceFee = volume.fullMulDivUp(insuranceFee, E6);
        // uint256 expectedProtocolFee = volume.fullMulDiv(protocolFee, E6);
        // uint256 expectedLpFee = volume.fullMulDivUp(lpFee, E6);
        // uint256 expectedTotalFee = expectedCreatorFee + expectedInsuranceFee + expectedLpFee + expectedProtocolFee;

        // assertEq(creatorFees, expectedCreatorFee);
        // assertEq(insurance, expectedInsuranceFee);
        // assertApproxEqAbs(protocolFees, expectedProtocolFee, 1);
        // assertEq(uint256(TAKER_MARGIN) - uint256(uint128(pos.margin)), expectedTotalFee);

        // (uint128 longOi, uint128 shortOi) = perp.openInterest();
        // assertEq(longOi, uint128(uint256(TAKER_LONG_PERP_DELTA)));
        // assertEq(shortOi, 0);

        // assertEq(
        //     SafeTransferLib.balanceOf(USDC, OPEN_TAKER_CALLER),
        //     expectedCreatorFee + expectedInsuranceFee + expectedProtocolFee
        // );
        // assertEq(
        //     SafeTransferLib.balanceOf(USDC, address(perp)),
        //     uint256(MAKER_MARGIN) + TAKER_MARGIN - expectedCreatorFee - expectedInsuranceFee - expectedProtocolFee
        // );
    }

    function test_openTaker_short_success() public {
        (, Perp perp,) = deployBeaconAndPerp();
        openMaker(perp);

        deal(USDC, OPEN_TAKER_CALLER, TAKER_MARGIN);
        vm.startPrank(OPEN_TAKER_CALLER);
        SafeTransferLib.safeApprove(USDC, address(perp), TAKER_MARGIN);
        uint256 posId = perp.openTaker(
            OpenTakerParams({
                holder: TAKER_HOLDER, margin: TAKER_MARGIN, perpDelta: TAKER_SHORT_PERP_DELTA, amt1Limit: 1
            })
        );
        vm.stopPrank();

        Position memory pos = position(perp, posId);
        assertEq(pos.delta.amount0(), TAKER_SHORT_PERP_DELTA);
        assertGt(pos.delta.amount1(), 0);

        (uint128 longOi, uint128 shortOi) = perp.openInterest();
        assertEq(longOi, 0);
        assertEq(shortOi, uint128(uint256(-TAKER_SHORT_PERP_DELTA)));
    }

    function test_openTaker_reverts_InvalidHolder() public {
        (, Perp perp,) = deployBeaconAndPerp();
        openMaker(perp);

        deal(USDC, OPEN_TAKER_CALLER, TAKER_MARGIN);
        vm.prank(OPEN_TAKER_CALLER);
        SafeTransferLib.safeApprove(USDC, address(perp), TAKER_MARGIN);

        vm.expectRevert();
        vm.prank(OPEN_TAKER_CALLER);
        perp.openTaker(
            OpenTakerParams({
                holder: address(0), margin: TAKER_MARGIN, perpDelta: TAKER_LONG_PERP_DELTA, amt1Limit: MAX_AMT1_IN
            })
        );
    }

    function test_openTaker_reverts_MarginTooLow() public {
        (, Perp perp,) = deployBeaconAndPerp();
        openMaker(perp);

        vm.expectRevert(MarginTooLow.selector);
        vm.prank(OPEN_TAKER_CALLER);
        perp.openTaker(
            OpenTakerParams({
                holder: TAKER_HOLDER,
                margin: uint128(MIN_OPENING_MARGIN - 1),
                perpDelta: TAKER_LONG_PERP_DELTA,
                amt1Limit: MAX_AMT1_IN
            })
        );
    }

    function test_openTaker_reverts_ZeroDelta() public {
        (, Perp perp,) = deployBeaconAndPerp();
        openMaker(perp);

        vm.expectRevert(ZeroDelta.selector);
        vm.prank(OPEN_TAKER_CALLER);
        perp.openTaker(
            OpenTakerParams({holder: TAKER_HOLDER, margin: TAKER_MARGIN, perpDelta: 0, amt1Limit: MAX_AMT1_IN})
        );
    }

    function test_openTaker_reverts_MaxAmtExceeded() public {
        (, Perp perp,) = deployBeaconAndPerp();
        openMaker(perp);

        deal(USDC, OPEN_TAKER_CALLER, TAKER_MARGIN);
        vm.prank(OPEN_TAKER_CALLER);
        SafeTransferLib.safeApprove(USDC, address(perp), TAKER_MARGIN);

        vm.expectRevert(MaxAmtExceeded.selector);
        vm.prank(OPEN_TAKER_CALLER);
        perp.openTaker(
            OpenTakerParams({
                holder: TAKER_HOLDER, margin: TAKER_MARGIN, perpDelta: TAKER_LONG_PERP_DELTA, amt1Limit: 0
            })
        );
    }

    function test_openTaker_reverts_MinAmtUnmet() public {
        (, Perp perp,) = deployBeaconAndPerp();
        openMaker(perp);

        deal(USDC, OPEN_TAKER_CALLER, TAKER_MARGIN);
        vm.prank(OPEN_TAKER_CALLER);
        SafeTransferLib.safeApprove(USDC, address(perp), TAKER_MARGIN);

        vm.expectRevert(MinAmtUnmet.selector);
        vm.prank(OPEN_TAKER_CALLER);
        perp.openTaker(
            OpenTakerParams({
                holder: TAKER_HOLDER,
                margin: TAKER_MARGIN,
                perpDelta: TAKER_SHORT_PERP_DELTA,
                amt1Limit: type(uint256).max
            })
        );
    }

    function test_openTaker_reverts_LongUtilizationExceeded() public {
        (, Perp perp,) = deployBeaconAndPerp();
        openMaker(perp);
        (uint128 longCapacity,) = perp.capacity();

        deal(USDC, OPEN_TAKER_CALLER, TAKER_MARGIN);
        vm.prank(OPEN_TAKER_CALLER);
        SafeTransferLib.safeApprove(USDC, address(perp), TAKER_MARGIN);

        vm.expectRevert();
        vm.prank(OPEN_TAKER_CALLER);
        perp.openTaker(
            OpenTakerParams({
                holder: TAKER_HOLDER,
                margin: TAKER_MARGIN,
                perpDelta: int256(uint256(longCapacity) + 1),
                amt1Limit: MAX_AMT1_IN
            })
        );
    }

    function test_openTaker_reverts_ShortUtilizationExceeded() public {
        (, Perp perp,) = deployBeaconAndPerp();
        openMaker(perp);
        (, uint128 shortCapacity) = perp.capacity();

        deal(USDC, OPEN_TAKER_CALLER, TAKER_MARGIN);
        vm.prank(OPEN_TAKER_CALLER);
        SafeTransferLib.safeApprove(USDC, address(perp), TAKER_MARGIN);

        vm.expectRevert();
        vm.prank(OPEN_TAKER_CALLER);
        perp.openTaker(
            OpenTakerParams({
                holder: TAKER_HOLDER, margin: TAKER_MARGIN, perpDelta: -int256(uint256(shortCapacity) + 1), amt1Limit: 1
            })
        );
    }

    function test_openTaker_reverts_MarginRatioTooLow() public {
        FlatMarginRatios marginRatios_ = new FlatMarginRatios(1e6, 0.9e6, 0.8e6, 0.6e6, 0.05e6, 0.02e6);

        vm.prank(owner);
        moduleRegistry.registerModule(IModuleRegistry.Module.MarginRatios, address(marginRatios_));

        (, Perp perp,) = deployBeaconAndPerp(pricing, funding, fees, marginRatios_, priceImpact);
        openMaker(perp);

        deal(USDC, OPEN_TAKER_CALLER, TAKER_MARGIN);
        vm.prank(OPEN_TAKER_CALLER);
        SafeTransferLib.safeApprove(USDC, address(perp), TAKER_MARGIN);

        vm.expectRevert(MarginRatioTooLow.selector);
        vm.prank(OPEN_TAKER_CALLER);
        perp.openTaker(
            OpenTakerParams({
                holder: TAKER_HOLDER, margin: TAKER_MARGIN, perpDelta: TAKER_LONG_PERP_DELTA, amt1Limit: MAX_AMT1_IN
            })
        );
    }

    function test_openTaker_reverts_PriceImpactTooHigh() public {
        RejectingPriceImpact priceImpact_ = new RejectingPriceImpact();

        vm.prank(owner);
        moduleRegistry.registerModule(IModuleRegistry.Module.PriceImpact, address(priceImpact_));

        (, Perp perp,) = deployBeaconAndPerp(pricing, funding, fees, marginRatios, priceImpact_);
        openMaker(perp);

        deal(USDC, OPEN_TAKER_CALLER, TAKER_MARGIN);
        vm.prank(OPEN_TAKER_CALLER);
        SafeTransferLib.safeApprove(USDC, address(perp), TAKER_MARGIN);

        vm.expectRevert(PriceImpactTooHigh.selector);
        vm.prank(OPEN_TAKER_CALLER);
        perp.openTaker(
            OpenTakerParams({
                holder: TAKER_HOLDER, margin: TAKER_MARGIN, perpDelta: TAKER_LONG_PERP_DELTA, amt1Limit: MAX_AMT1_IN
            })
        );
    }
}
