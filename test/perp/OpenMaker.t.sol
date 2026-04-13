// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../Base.sol";
import {IPerp} from "../../src/interfaces/IPerp.sol";
import {Perp} from "../../src/Perp.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {USDC, MIN_OPENING_MARGIN} from "../../src/libraries/Constants.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {IModuleRegistry} from "../../src/interfaces/IModuleRegistry.sol";
import {IMarginRatios} from "../../src/interfaces/modules/IMarginRatios.sol";
import {FlatMarginRatios} from "../utils/PerpTestModules.sol";

contract OpenMakerTest is Base {
    using SafeCastLib for *;

    function test_openMaker_success() public {
        (, Perp perp, PoolId poolId) = deployBeaconAndPerp();
        (,,, IMarginRatios storedMarginRatios,,) = perp.modules();
        (, uint24 liqMr,) = storedMarginRatios.makerMarginRatios();

        deal(USDC, OPEN_MAKER_CALLER, MAKER_MARGIN);
        vm.prank(OPEN_MAKER_CALLER);
        SafeTransferLib.safeApprove(USDC, address(perp), MAKER_MARGIN);

        vm.prank(OPEN_MAKER_CALLER);
        uint256 posId =
            perp.openMaker(MAKER_HOLDER, MAKER_MARGIN, LIQUIDITY, TICK_LOWER, TICK_UPPER, MAX_AMT0_IN, MAX_AMT1_IN);

        IPerp.Position memory pos = position(perp, posId);
        assertEq(perp.ownerOf(posId), MAKER_HOLDER);
        assertEq(pos.margin, int256(uint256(MAKER_MARGIN)));
        assertEq(pos.delta.amount0(), -1235101);
        assertEq(pos.delta.amount1(), -75303541);
        assertEq(pos.lastCumlFundingX96, 0);
        assertEq(pos.liqMarginRatio, liqMr);

        IPerp.MakerDetails memory details = makerDetails(perp, posId);
        assertEq(details.tickLower, TICK_LOWER);
        assertEq(details.tickUpper, TICK_UPPER);
        assertEq(details.liquidity, LIQUIDITY.toInt128());
        assertEq(details.lastCumlFunding.belowX96, 0);
        assertEq(details.lastCumlFunding.withinX96, 0);
        assertEq(details.lastCumlFunding.divSqrtPriceWithinX96, 0);

        assertEq(StateLibrary.getLiquidity(poolManager, poolId), LIQUIDITY);
        assertEq(SafeTransferLib.balanceOf(USDC, address(perp)), MAKER_MARGIN);
        assertEq(SafeTransferLib.balanceOf(USDC, OPEN_MAKER_CALLER), 0);
    }

    function test_openMaker_reverts_InvalidHolder() public {
        (, Perp perp,) = deployBeaconAndPerp();

        deal(USDC, OPEN_MAKER_CALLER, MAKER_MARGIN);
        vm.prank(OPEN_MAKER_CALLER);
        SafeTransferLib.safeApprove(USDC, address(perp), MAKER_MARGIN);

        vm.expectRevert(IPerp.InvalidHolder.selector);
        vm.prank(OPEN_MAKER_CALLER);
        perp.openMaker(address(0), MAKER_MARGIN, LIQUIDITY, TICK_LOWER, TICK_UPPER, MAX_AMT0_IN, MAX_AMT1_IN);
    }

    function test_openMaker_reverts_MarginTooLow() public {
        (, Perp perp,) = deployBeaconAndPerp();

        vm.expectRevert(IPerp.MarginTooLow.selector);
        vm.prank(OPEN_MAKER_CALLER);
        perp.openMaker(
            MAKER_HOLDER, uint128(MIN_OPENING_MARGIN - 1), LIQUIDITY, TICK_LOWER, TICK_UPPER, MAX_AMT0_IN, MAX_AMT1_IN
        );
    }

    function test_openMaker_reverts_LiquidityTooLow() public {
        (, Perp perp,) = deployBeaconAndPerp();

        vm.expectRevert(IPerp.LiquidityTooLow.selector);
        vm.prank(OPEN_MAKER_CALLER);
        perp.openMaker(MAKER_HOLDER, MAKER_MARGIN, 0, TICK_LOWER, TICK_UPPER, MAX_AMT0_IN, MAX_AMT1_IN);
    }

    function test_openMaker_reverts_TicksOutOfBounds_lower() public {
        (, Perp perp,) = deployBeaconAndPerp();

        vm.expectRevert(IPerp.TicksOutOfBounds.selector);
        vm.prank(OPEN_MAKER_CALLER);
        perp.openMaker(MAKER_HOLDER, MAKER_MARGIN, LIQUIDITY, -138181, TICK_UPPER, MAX_AMT0_IN, MAX_AMT1_IN);
    }

    function test_openMaker_reverts_TicksOutOfBounds_upper() public {
        (, Perp perp,) = deployBeaconAndPerp();

        vm.expectRevert(IPerp.TicksOutOfBounds.selector);
        vm.prank(OPEN_MAKER_CALLER);
        perp.openMaker(MAKER_HOLDER, MAKER_MARGIN, LIQUIDITY, TICK_LOWER, 138181, MAX_AMT0_IN, MAX_AMT1_IN);
    }

    function test_openMaker_reverts_MaxAmtExceeded() public {
        (, Perp perp,) = deployBeaconAndPerp();

        deal(USDC, OPEN_MAKER_CALLER, MAKER_MARGIN);
        vm.prank(OPEN_MAKER_CALLER);
        SafeTransferLib.safeApprove(USDC, address(perp), MAKER_MARGIN);

        vm.expectRevert(IPerp.MaxAmtExceeded.selector);
        vm.prank(OPEN_MAKER_CALLER);
        perp.openMaker(MAKER_HOLDER, MAKER_MARGIN, LIQUIDITY, TICK_LOWER, TICK_UPPER, 0, 0);
    }

    function test_openMaker_reverts_MarginRatioTooLow() public {
        FlatMarginRatios marginRatios_ = new FlatMarginRatios(2e6, 1e6, 0.9e6, 0.1e6, 0.05e6, 0.02e6);

        vm.prank(owner);
        moduleRegistry.registerModule(IModuleRegistry.Module.MarginRatios, address(marginRatios_));

        (, Perp perp,) = deployBeaconAndPerp(pricing, funding, fees, marginRatios_, priceImpact);

        deal(USDC, OPEN_MAKER_CALLER, MAKER_MARGIN);
        vm.prank(OPEN_MAKER_CALLER);
        SafeTransferLib.safeApprove(USDC, address(perp), MAKER_MARGIN);

        vm.expectRevert(IPerp.MarginRatioTooLow.selector);
        vm.prank(OPEN_MAKER_CALLER);
        perp.openMaker(MAKER_HOLDER, MAKER_MARGIN, LIQUIDITY, TICK_LOWER, TICK_UPPER, MAX_AMT0_IN, MAX_AMT1_IN);
    }
}
