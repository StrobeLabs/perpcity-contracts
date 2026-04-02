// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../Base.sol";
import {IPerp} from "../../src/interfaces/IPerp.sol";
import {IPerpFactory} from "../../src/interfaces/IPerpFactory.sol";
import {Perp} from "../../src/Perp.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {USDC} from "../../src/libraries/Constants.sol";
import {FlatFees, FlatMarginRatios, WidePriceImpact} from "../utils/PerpTestModules.sol";

contract LiquidateTakerTest is Base {
    function test_liquidateTaker_reverts_PositionDoesNotExist_for_uninitialized_position() public {
        (, Perp perp,) = deployBeaconAndPerp();

        vm.expectRevert(IPerp.PositionDoesNotExist.selector);
        vm.prank(OPEN_MAKER_CALLER);
        perp.liquidateTaker(1);
    }

    function test_liquidateTaker_reverts_NotLiquidatable_when_healthy() public {
        (, Perp perp,) = deployBeaconAndPerp();
        openMaker(perp);
        uint256 posId = openTaker(perp, TAKER_HOLDER, TAKER_HOLDER, TAKER_MARGIN, TAKER_LONG_PERP_DELTA);

        vm.expectRevert(IPerp.NotLiquidatable.selector);
        vm.prank(OPEN_MAKER_CALLER);
        perp.liquidateTaker(posId);
    }

    function test_liquidateTaker_success_closes_liquidatable_position_and_pays_liquidator() public {
        FlatMarginRatios marginRatios_ = new FlatMarginRatios(1e6, 0.9e6, 0.8e6, 0.1e6, 0.12e6, 0.05e6);
        WidePriceImpact priceImpact_ = new WidePriceImpact();

        vm.startPrank(owner);
        perpFactory.registerModule(IPerpFactory.Module.MarginRatios, address(marginRatios_));
        perpFactory.registerModule(IPerpFactory.Module.PriceImpact, address(priceImpact_));
        vm.stopPrank();

        (, Perp perp,) = deployBeaconAndPerp(pricing, funding, fees, marginRatios_, priceImpact_);
        openMaker(perp, OPEN_MAKER_CALLER, MAKER_HOLDER, 800e6, EXTRA_LIQUIDITY, TICK_LOWER, TICK_UPPER);

        uint256 posId = openTaker(perp, TAKER_HOLDER, TAKER_HOLDER, 6e6, MEDIUM_LONG_PERP_DELTA);
        openTaker(perp, makeAddr("pressureShort"), makeAddr("pressureShortHolder"), 300e6, LARGE_SHORT_PERP_DELTA);
        openTaker(perp, makeAddr("pressureShort2"), makeAddr("pressureShortHolder2"), 200e6, MEDIUM_SHORT_PERP_DELTA);

        (,, uint256 marginRatio,,) = perp.unrealizedTakerValues(posId);
        assertLt(marginRatio, 0.12e6);

        uint256 liquidatorBalanceBefore = SafeTransferLib.balanceOf(USDC, OPEN_MAKER_CALLER);

        vm.prank(OPEN_MAKER_CALLER);
        perp.liquidateTaker(posId);

        vm.expectRevert();
        perp.ownerOf(posId);

        (uint128 longOi, uint128 shortOi) = perp.openInterest();
        assertEq(longOi, 0);
        assertEq(shortOi, uint128(uint256((-LARGE_SHORT_PERP_DELTA) - MEDIUM_SHORT_PERP_DELTA)));
        assertGt(SafeTransferLib.balanceOf(USDC, OPEN_MAKER_CALLER), liquidatorBalanceBefore);
    }

    function test_liquidateTaker_success_socializes_bad_debt_to_open_takers() public {
        FlatMarginRatios marginRatios_ = new FlatMarginRatios(1e6, 0.9e6, 0.8e6, 0.1e6, 0.12e6, 0.05e6);
        WidePriceImpact priceImpact_ = new WidePriceImpact();
        FlatFees fees_ = new FlatFees(0.0001e6, 0.001e6, 0.01e6, 0.01e18, 0.01e18, 2e6);

        vm.startPrank(owner);
        perpFactory.registerModule(IPerpFactory.Module.Fees, address(fees_));
        perpFactory.registerModule(IPerpFactory.Module.MarginRatios, address(marginRatios_));
        perpFactory.registerModule(IPerpFactory.Module.PriceImpact, address(priceImpact_));
        vm.stopPrank();

        (, Perp perp,) = deployBeaconAndPerp(pricing, funding, fees_, marginRatios_, priceImpact_);
        openMaker(perp, OPEN_MAKER_CALLER, MAKER_HOLDER, 800e6, EXTRA_LIQUIDITY, TICK_LOWER, TICK_UPPER);

        uint256 victimPosId = openTaker(perp, TAKER_HOLDER, TAKER_HOLDER, 6e6, MEDIUM_LONG_PERP_DELTA);
        uint256 survivorPosId =
            openTaker(perp, makeAddr("survivorTaker"), makeAddr("survivorHolder"), 200e6, TAKER_LONG_PERP_DELTA);
        openTaker(perp, makeAddr("pressureShort"), makeAddr("pressureShortHolder"), 300e6, LARGE_SHORT_PERP_DELTA);
        openTaker(perp, makeAddr("pressureShort2"), makeAddr("pressureShortHolder2"), 200e6, MEDIUM_SHORT_PERP_DELTA);

        (int256 survivorEquityBefore,,,,) = perp.unrealizedTakerValues(survivorPosId);
        (,, uint256 victimMarginRatioBefore,,) = perp.unrealizedTakerValues(victimPosId);
        assertLt(victimMarginRatioBefore, 0.12e6);

        uint256 insuranceBefore;
        uint256 badDebtBefore;
        (insuranceBefore,) = perp.feeFund();
        (badDebtBefore,,,,,,) = perp.cumulatives();

        vm.prank(OPEN_MAKER_CALLER);
        perp.liquidateTaker(victimPosId);

        vm.expectRevert();
        perp.ownerOf(victimPosId);

        (int256 survivorEquityAfter,,,,) = perp.unrealizedTakerValues(survivorPosId);
        uint256 insuranceAfter;
        uint256 badDebtAfter;
        (insuranceAfter,) = perp.feeFund();
        (badDebtAfter,,,,,,) = perp.cumulatives();

        assertGt(badDebtAfter, badDebtBefore);
        assertLt(insuranceAfter, insuranceBefore);
        assertLt(survivorEquityAfter, survivorEquityBefore);
    }
}
