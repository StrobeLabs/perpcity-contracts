// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../Base.sol";
import {IPerpFactory} from "../../src/interfaces/IPerpFactory.sol";
import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";
import {Q96, MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96} from "../../src/libraries/Constants.sol";
import {Perp} from "../../src/Perp.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IFees} from "../../src/interfaces/modules/IFees.sol";
import {IPricing} from "../../src/interfaces/modules/IPricing.sol";
import {IFunding} from "../../src/interfaces/modules/IFunding.sol";
import {IMarginRatios} from "../../src/interfaces/modules/IMarginRatios.sol";
import {IPriceImpact} from "../../src/interfaces/modules/IPriceImpact.sol";

contract CreatePerpTest is Base {
    using FixedPointMathLib for *;
    using SafeTransferLib for address;

    function test_createPerp() public {
        IBeacon beacon = deployAndRegisterBeacon(INITIAL_INDEX);
        Perp perp = Perp(address(perpFactory.createPerp(beacon, pricing, funding, fees, marginRatios, priceImpact, EMA_WINDOW, FEE_CONTROLLER, name, symbol)));

        // perp state
        assert(perpFactory.perps(perp));
        assertEq(address(perp.PERP_FACTORY()), address(perpFactory));
        assertEq(address(perp.BEACON()), address(beacon));
        assertEq(address(perp.PRICING()), address(pricing));
        assertEq(address(perp.FUNDING()), address(funding));
        assertEq(address(perp.FEES()), address(fees));
        assertEq(address(perp.MARGIN_RATIOS()), address(marginRatios));
        assertEq(address(perp.PRICE_IMPACT()), address(priceImpact));
        assertEq(perp.EMA_WINDOW(), EMA_WINDOW);
        assertEq(perp.feeController(), FEE_CONTROLLER);
        assertEq(perp.protocolFee(), perpFactory.protocolFee());
        assertEq(perp.name(), name);
        assertEq(perp.symbol(), symbol);
        assertEq(perp.emaMarkX96(), INITIAL_INDEX);
        assertEq(perp.emaIndexX96(), INITIAL_INDEX);
        assertEq(perp.lastTouch(), block.timestamp);

        // uniswap pool state
        PoolId poolId = perp.POOL_ID();
        (uint160 sqrtPriceX96, , , ) = StateLibrary.getSlot0(poolManager, poolId);
        assertApproxEqAbs(sqrtPriceX96.fullMulDiv(sqrtPriceX96, Q96), INITIAL_INDEX, 2000);

        // accounting token balances
        address currency0 = Currency.unwrap(perp.CURRENCY_0());
        address currency1 = Currency.unwrap(perp.CURRENCY_1());
        uint256 poolManagerCurrency0Balance = currency0.balanceOf(address(poolManager));
        uint256 poolManagerCurrency1Balance = currency1.balanceOf(address(poolManager));
        assertEq(poolManagerCurrency0Balance, currency0.totalSupply());
        assertEq(poolManagerCurrency1Balance, currency1.totalSupply());
    }

    function test_createPerp_reverts_BeaconNotRegistered() public {
        IBeacon invalidBeacon = IBeacon(makeAddr("invalidBeacon"));
        vm.expectRevert(IPerpFactory.BeaconNotRegistered.selector);
        perpFactory.createPerp(invalidBeacon, pricing, funding, fees, marginRatios, priceImpact, EMA_WINDOW, FEE_CONTROLLER, name, symbol);
    }

    function test_createPerp_reverts_ModuleNotRegistered() public {
        IBeacon beacon = deployAndRegisterBeacon();

        IPricing invalidPricing = IPricing(makeAddr("invalidPricing"));
        vm.expectRevert(IPerpFactory.ModuleNotRegistered.selector);
        perpFactory.createPerp(beacon, invalidPricing, funding, fees, marginRatios, priceImpact, EMA_WINDOW, FEE_CONTROLLER, name, symbol);

        IFees invalidFees = IFees(makeAddr("invalidFees"));
        vm.expectRevert(IPerpFactory.ModuleNotRegistered.selector);
        perpFactory.createPerp(beacon, pricing, funding, invalidFees, marginRatios, priceImpact, EMA_WINDOW, FEE_CONTROLLER, name, symbol);

        IMarginRatios invalidMarginRatios = IMarginRatios(makeAddr("invalidMarginRatios"));
        vm.expectRevert(IPerpFactory.ModuleNotRegistered.selector);
        perpFactory.createPerp(beacon, pricing, funding, fees, invalidMarginRatios, priceImpact, EMA_WINDOW, FEE_CONTROLLER, name, symbol);

        IPriceImpact invalidPriceImpact = IPriceImpact(makeAddr("invalidPriceImpact"));
        vm.expectRevert(IPerpFactory.ModuleNotRegistered.selector);
        perpFactory.createPerp(beacon, pricing, funding, fees, marginRatios, invalidPriceImpact, EMA_WINDOW, FEE_CONTROLLER, name, symbol);
    }

    function test_createPerp_reverts_StartingPriceTooLow() public {
        uint256 sqrtIndexX96 = MIN_SQRT_PRICE_X96 - 1;
        uint256 indexX96 = sqrtIndexX96.fullMulDiv(sqrtIndexX96, Q96);
        IBeacon beacon = deployAndRegisterBeacon(indexX96);

        vm.expectRevert(IPerpFactory.StartingPriceTooLow.selector);
        perpFactory.createPerp(beacon, pricing, funding, fees, marginRatios, priceImpact, EMA_WINDOW, FEE_CONTROLLER, name, symbol);
    }

    function test_createPerp_reverts_StartingPriceTooHigh() public {
        uint256 sqrtIndexX96 = MAX_SQRT_PRICE_X96 + 1;
        uint256 indexX96 = sqrtIndexX96.fullMulDivUp(sqrtIndexX96, Q96);
        IBeacon beacon = deployAndRegisterBeacon(indexX96);

        vm.expectRevert(IPerpFactory.StartingPriceTooHigh.selector);
        perpFactory.createPerp(beacon, pricing, funding, fees, marginRatios, priceImpact, EMA_WINDOW, FEE_CONTROLLER, name, symbol);
    }
}