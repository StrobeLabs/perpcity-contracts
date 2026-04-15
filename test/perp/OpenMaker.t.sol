// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../Base.sol";
import "../../src/libraries/Errors.sol";
import "../../src/libraries/SharedStructs.sol";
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
        uint256 posId = perp.openMaker(
            OpenMakerParams({
                holder: MAKER_HOLDER,
                margin: MAKER_MARGIN,
                tickLower: TICK_LOWER,
                tickUpper: TICK_UPPER,
                liquidity: LIQUIDITY,
                maxAmt0In: MAX_AMT0_IN,
                maxAmt1In: MAX_AMT1_IN
            })
        );

        Position memory pos = position(perp, posId);
        assertEq(perp.ownerOf(posId), MAKER_HOLDER);
        assertEq(pos.margin, MAKER_MARGIN);
        assertEq(pos.delta.amount0(), -1235101);
        assertEq(pos.delta.amount1(), -75303541);
        assertEq(pos.lastCumlFundingX96, 0);
        assertEq(pos.liqMarginRatio, liqMr);

        Maker memory details = makerDetails(perp, posId);
        assertEq(details.tickLower, TICK_LOWER);
        assertEq(details.tickUpper, TICK_UPPER);
        assertEq(details.liquidity, LIQUIDITY);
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

        vm.expectRevert();
        vm.prank(OPEN_MAKER_CALLER);
        perp.openMaker(
            OpenMakerParams({
                holder: address(0),
                margin: MAKER_MARGIN,
                tickLower: TICK_LOWER,
                tickUpper: TICK_UPPER,
                liquidity: LIQUIDITY,
                maxAmt0In: MAX_AMT0_IN,
                maxAmt1In: MAX_AMT1_IN
            })
        );
    }

    function test_openMaker_reverts_MarginTooLow() public {
        (, Perp perp,) = deployBeaconAndPerp();

        vm.expectRevert(MarginTooLow.selector);
        vm.prank(OPEN_MAKER_CALLER);
        perp.openMaker(
            OpenMakerParams({
                holder: MAKER_HOLDER,
                margin: uint128(MIN_OPENING_MARGIN - 1),
                tickLower: TICK_LOWER,
                tickUpper: TICK_UPPER,
                liquidity: LIQUIDITY,
                maxAmt0In: MAX_AMT0_IN,
                maxAmt1In: MAX_AMT1_IN
            })
        );
    }

    function test_openMaker_reverts_LiquidityTooLow() public {
        (, Perp perp,) = deployBeaconAndPerp();

        vm.expectRevert(ZeroLiquidity.selector);
        vm.prank(OPEN_MAKER_CALLER);
        perp.openMaker(
            OpenMakerParams({
                holder: MAKER_HOLDER,
                margin: MAKER_MARGIN,
                tickLower: TICK_LOWER,
                tickUpper: TICK_UPPER,
                liquidity: 0,
                maxAmt0In: MAX_AMT0_IN,
                maxAmt1In: MAX_AMT1_IN
            })
        );
    }

    function test_openMaker_reverts_TicksOutOfBounds_lower() public {
        (, Perp perp,) = deployBeaconAndPerp();

        vm.expectRevert(TicksOutOfBounds.selector);
        vm.prank(OPEN_MAKER_CALLER);
        perp.openMaker(
            OpenMakerParams({
                holder: MAKER_HOLDER,
                margin: MAKER_MARGIN,
                tickLower: -138181,
                tickUpper: TICK_UPPER,
                liquidity: LIQUIDITY,
                maxAmt0In: MAX_AMT0_IN,
                maxAmt1In: MAX_AMT1_IN
            })
        );
    }

    function test_openMaker_reverts_TicksOutOfBounds_upper() public {
        (, Perp perp,) = deployBeaconAndPerp();

        vm.expectRevert(TicksOutOfBounds.selector);
        vm.prank(OPEN_MAKER_CALLER);
        perp.openMaker(
            OpenMakerParams({
                holder: MAKER_HOLDER,
                margin: MAKER_MARGIN,
                tickLower: TICK_LOWER,
                tickUpper: 138181,
                liquidity: LIQUIDITY,
                maxAmt0In: MAX_AMT0_IN,
                maxAmt1In: MAX_AMT1_IN
            })
        );
    }

    function test_openMaker_reverts_MaxAmtExceeded() public {
        (, Perp perp,) = deployBeaconAndPerp();

        deal(USDC, OPEN_MAKER_CALLER, MAKER_MARGIN);
        vm.prank(OPEN_MAKER_CALLER);
        SafeTransferLib.safeApprove(USDC, address(perp), MAKER_MARGIN);

        vm.expectRevert(MaxAmtExceeded.selector);
        vm.prank(OPEN_MAKER_CALLER);
        perp.openMaker(
            OpenMakerParams({
                holder: MAKER_HOLDER,
                margin: MAKER_MARGIN,
                tickLower: TICK_LOWER,
                tickUpper: TICK_UPPER,
                liquidity: LIQUIDITY,
                maxAmt0In: 0,
                maxAmt1In: 0
            })
        );
    }

    function test_openMaker_reverts_MarginRatioTooLow() public {
        FlatMarginRatios marginRatios_ = new FlatMarginRatios(2e6, 1e6, 0.9e6, 0.1e6, 0.05e6, 0.02e6);

        vm.prank(owner);
        moduleRegistry.registerModule(IModuleRegistry.Module.MarginRatios, address(marginRatios_));

        (, Perp perp,) = deployBeaconAndPerp(pricing, funding, fees, marginRatios_, priceImpact);

        deal(USDC, OPEN_MAKER_CALLER, MAKER_MARGIN);
        vm.prank(OPEN_MAKER_CALLER);
        SafeTransferLib.safeApprove(USDC, address(perp), MAKER_MARGIN);

        vm.expectRevert(MarginRatioTooLow.selector);
        vm.prank(OPEN_MAKER_CALLER);
        perp.openMaker(
            OpenMakerParams({
                holder: MAKER_HOLDER,
                margin: MAKER_MARGIN,
                tickLower: TICK_LOWER,
                tickUpper: TICK_UPPER,
                liquidity: LIQUIDITY,
                maxAmt0In: MAX_AMT0_IN,
                maxAmt1In: MAX_AMT1_IN
            })
        );
    }
}
