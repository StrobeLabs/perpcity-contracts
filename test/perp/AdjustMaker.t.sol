// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../Base.sol";
import "../../src/libraries/Errors.sol";
import "../../src/libraries/SharedStructs.sol";
import {IModuleRegistry} from "../../src/interfaces/IModuleRegistry.sol";
import {Perp} from "../../src/Perp.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {USDC} from "../../src/libraries/Constants.sol";
import {FlatFees, FlatMarginRatios, WidePriceImpact} from "../utils/PerpTestModules.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";

contract AdjustMakerTest is Base {
    using FixedPointMathLib for uint256;

    function test_adjustMaker_reverts_UnauthorizedCaller() public {
        (, Perp perp,) = deployBeaconAndPerp();
        uint256 posId = openMaker(perp);

        vm.expectRevert(UnauthorizedCaller.selector);
        vm.prank(OPEN_TAKER_CALLER);
        perp.adjustMaker(
            AdjustMakerParams({
                posId: posId, marginDelta: 0, liquidityDelta: 1, amt0Limit: MAX_AMT0_IN, amt1Limit: MAX_AMT1_IN
            })
        );
    }

    function test_adjustMaker_reverts_ShortUtilizationExceeded_on_full_remove_without_remaining_capacity() public {
        (, Perp perp,) = deployBeaconAndPerp();
        uint256 posId = openMaker(perp);

        vm.expectRevert(ShortUtilizationExceeded.selector);
        vm.prank(MAKER_HOLDER);
        perp.adjustMaker(
            AdjustMakerParams({
                posId: posId, marginDelta: 0, liquidityDelta: -int128(LIQUIDITY), amt0Limit: 0, amt1Limit: 0
            })
        );
    }

    function test_adjustMaker_success_adds_margin_and_liquidity() public {
        (, Perp perp,) = deployBeaconAndPerp();
        uint256 posId = openMaker(perp);

        deal(USDC, MAKER_HOLDER, 50e6);
        vm.startPrank(MAKER_HOLDER);
        SafeTransferLib.safeApprove(USDC, address(perp), 50e6);
        perp.adjustMaker(
            AdjustMakerParams({
                posId: posId, marginDelta: 50e6, liquidityDelta: 0.2e8, amt0Limit: MAX_AMT0_IN, amt1Limit: MAX_AMT1_IN
            })
        );
        vm.stopPrank();

        Position memory pos = position(perp, posId);
        Maker memory details = makerDetails(perp, posId);
        assertGt(pos.margin, MAKER_MARGIN);
        assertEq(details.liquidity, 1.2e8);
    }

    function test_adjustMaker_success_collects_fees_with_zero_liquidity_delta() public {
        (, Perp perp,) = deployBeaconAndPerp();
        uint256 posId = openMaker(perp);
        openTaker(perp, OPEN_TAKER_CALLER, TAKER_HOLDER, TAKER_MARGIN, TAKER_LONG_PERP_DELTA);

        uint128 marginBefore = position(perp, posId).margin;

        vm.prank(MAKER_HOLDER);
        perp.adjustMaker(
            AdjustMakerParams({posId: posId, marginDelta: 0, liquidityDelta: 0, amt0Limit: 0, amt1Limit: 0})
        );

        assertGt(position(perp, posId).margin, marginBefore);
    }

    function test_adjustMaker_reverts_MarginTooLow_on_excess_withdrawal() public {
        (, Perp perp,) = deployBeaconAndPerp();
        uint256 posId = openMaker(perp);

        vm.expectRevert(MarginTooLow.selector);
        vm.prank(MAKER_HOLDER);
        perp.adjustMaker(
            AdjustMakerParams({
                posId: posId, marginDelta: -196e6, liquidityDelta: 1, amt0Limit: MAX_AMT0_IN, amt1Limit: MAX_AMT1_IN
            })
        );
    }

    function test_adjustMaker_reverts_MinAmtUnmet_on_remove() public {
        (, Perp perp,) = deployBeaconAndPerp();
        uint256 posId = openMaker(perp);

        vm.expectRevert(MinAmtUnmet.selector);
        vm.prank(MAKER_HOLDER);
        perp.adjustMaker(
            AdjustMakerParams({
                posId: posId,
                marginDelta: 0,
                liquidityDelta: -0.1e8,
                amt0Limit: type(uint256).max,
                amt1Limit: type(uint256).max
            })
        );
    }

    function test_adjustMaker_withdrawal_fee_reduces_bad_debt_on_margin_withdrawal() public {
        FlatMarginRatios marginRatios_ = new FlatMarginRatios(1e6, 0.9e6, 0.8e6, 0.1e6, 0.12e6, 0.05e6);
        WidePriceImpact priceImpact_ = new WidePriceImpact();
        FlatFees fees_ = new FlatFees(0.0001e6, 0.001e6, 0.01e6, 0.01e18, 0.01e18, 2e6);

        vm.startPrank(owner);
        moduleRegistry.registerModule(IModuleRegistry.Module.Fees, address(fees_));
        moduleRegistry.registerModule(IModuleRegistry.Module.MarginRatios, address(marginRatios_));
        moduleRegistry.registerModule(IModuleRegistry.Module.PriceImpact, address(priceImpact_));
        vm.stopPrank();

        (, Perp perp,) = deployBeaconAndPerp(pricing, funding, fees_, marginRatios_, priceImpact_);
        uint256 makerPosId = openMaker(perp, OPEN_MAKER_CALLER, MAKER_HOLDER, 140e6, LIQUIDITY, TICK_LOWER, TICK_UPPER);
        address survivorMakerHolder = makeAddr("survivorMakerHolder");
        uint256 survivorMakerPosId =
            openMaker(perp, makeAddr("deepMaker"), survivorMakerHolder, 800e6, EXTRA_LIQUIDITY, TICK_LOWER, TICK_UPPER);
        openTaker(perp, makeAddr("survivorTaker"), makeAddr("survivorHolder"), 200e6, TAKER_LONG_PERP_DELTA);
        openTaker(perp, OPEN_TAKER_CALLER, OPEN_TAKER_CALLER, 150e6, MEDIUM_LONG_PERP_DELTA);
        openTaker(perp, makeAddr("pressureLong2"), makeAddr("pressureLongHolder2"), 100e6, TAKER_LONG_PERP_DELTA);

        vm.prank(OPEN_TAKER_CALLER);
        perp.liquidateMaker(makerPosId, OPEN_TAKER_CALLER);

        uint256 ownerBalanceBefore = SafeTransferLib.balanceOf(USDC, survivorMakerHolder);

        vm.prank(survivorMakerHolder);
        perp.adjustMaker(
            AdjustMakerParams({
                posId: survivorMakerPosId, marginDelta: -5e6, liquidityDelta: 0, amt0Limit: 0, amt1Limit: 0
            })
        );

        assertLt(SafeTransferLib.balanceOf(USDC, survivorMakerHolder) - ownerBalanceBefore, 5e6);
    }
}
