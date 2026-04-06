// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../Base.sol";
import {IPerp} from "../../src/interfaces/IPerp.sol";
import {IPerpFactory} from "../../src/interfaces/IPerpFactory.sol";
import {Perp} from "../../src/Perp.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {USDC} from "../../src/libraries/Constants.sol";
import {FlatFees, FlatMarginRatios, WidePriceImpact} from "../utils/PerpTestModules.sol";

contract LiquidateMakerTest is Base {
    function test_liquidateMaker_reverts_PositionDoesNotExist_for_uninitialized_position() public {
        (, Perp perp,) = deployBeaconAndPerp();

        vm.expectRevert(IPerp.PositionDoesNotExist.selector);
        vm.prank(OPEN_TAKER_CALLER);
        perp.liquidateMaker(1);
    }

    function test_liquidateMaker_reverts_NotLiquidatable_when_healthy() public {
        (, Perp perp,) = deployBeaconAndPerp();
        uint256 posId = openMaker(perp);

        vm.expectRevert(IPerp.NotLiquidatable.selector);
        vm.prank(OPEN_TAKER_CALLER);
        perp.liquidateMaker(posId);
    }

    function test_liquidateMaker_success_socializes_bad_debt_to_open_takers() public {
        FlatMarginRatios marginRatios_ = new FlatMarginRatios(1e6, 1e6, 0.9e6, 0.1e6, 0.05e6, 0.02e6);
        WidePriceImpact priceImpact_ = new WidePriceImpact();
        FlatFees fees_ = new FlatFees(0.0001e6, 0.001e6, 0.01e6, 0.01e18, 0.01e18, 2e6);

        vm.startPrank(owner);
        perpFactory.registerModule(IPerpFactory.Module.Fees, address(fees_));
        perpFactory.registerModule(IPerpFactory.Module.MarginRatios, address(marginRatios_));
        perpFactory.registerModule(IPerpFactory.Module.PriceImpact, address(priceImpact_));
        vm.stopPrank();

        (, Perp perp,) = deployBeaconAndPerp(pricing, funding, fees_, marginRatios_, priceImpact_);

        uint256 makerPosId = openMaker(perp, OPEN_MAKER_CALLER, MAKER_HOLDER, 140e6, LIQUIDITY, TICK_LOWER, TICK_UPPER);
        openMaker(
            perp, makeAddr("deepMaker"), makeAddr("deepMakerHolder"), 800e6, EXTRA_LIQUIDITY, TICK_LOWER, TICK_UPPER
        );
        uint256 survivorTakerPosId =
            openTaker(perp, makeAddr("survivorTaker"), makeAddr("survivorHolder"), 200e6, TAKER_LONG_PERP_DELTA);
        openTaker(perp, OPEN_TAKER_CALLER, OPEN_TAKER_CALLER, 150e6, MEDIUM_LONG_PERP_DELTA);
        openTaker(perp, makeAddr("pressureLong2"), makeAddr("pressureLongHolder2"), 100e6, TAKER_LONG_PERP_DELTA);

        (int256 survivorEquityBefore,,,,) = perp.unrealizedTakerValues(survivorTakerPosId);
        (,, uint256 makerMarginRatioBefore,,,) = perp.unrealizedMakerValues(makerPosId);
        assertLt(makerMarginRatioBefore, 1.05e6);

        uint256 insuranceBefore;
        uint256 badDebtBefore;
        (insuranceBefore,) = perp.feeFund();
        (badDebtBefore,,,,,,) = perp.cumulatives();

        vm.prank(OPEN_TAKER_CALLER);
        perp.liquidateMaker(makerPosId);

        IPerp.Position memory makerPosAfter = position(perp, makerPosId);
        IPerp.TakerDetails memory makerTakerDetails = takerDetails(perp, makerPosId);
        (int256 survivorEquityAfter,,,,) = perp.unrealizedTakerValues(survivorTakerPosId);

        uint256 insuranceAfter;
        uint256 badDebtAfter;
        (insuranceAfter,) = perp.feeFund();
        (badDebtAfter,,,,,,) = perp.cumulatives();

        assertEq(perp.ownerOf(makerPosId), MAKER_HOLDER);
        assertEq(makerPosAfter.margin, 0);
        assertTrue(makerPosAfter.delta.amount0() != 0);
        assertGt(badDebtAfter, badDebtBefore);
        assertLt(insuranceAfter, insuranceBefore);
        assertEq(makerTakerDetails.lastCumlBadDebtX96, badDebtAfter);
        assertLt(survivorEquityAfter, survivorEquityBefore);
    }
}
