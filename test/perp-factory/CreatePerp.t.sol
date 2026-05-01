// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../Base.sol";
import {Vm} from "forge-std/Vm.sol";
import "../../src/libraries/Errors.sol";
import "../../src/libraries/SharedStructs.sol";
import {IPerpFactory} from "../../src/interfaces/IPerpFactory.sol";
import {IModuleRegistry} from "../../src/interfaces/IModuleRegistry.sol";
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
import {AccountingToken} from "../../src/AccountingToken.sol";
import {Pricing} from "../../src/modules/Pricing.sol";
import {Funding} from "../../src/modules/Funding.sol";
import {Fees} from "../../src/modules/Fees.sol";
import {MarginRatios} from "../../src/modules/MarginRatios.sol";
import {PriceImpact} from "../../src/modules/PriceImpact.sol";
import {LibClone} from "@solady/src/utils/LibClone.sol";

contract CreatePerpTest is Base {
    using FixedPointMathLib for *;
    using SafeTransferLib for address;

    function test_createPerp() public {
        IBeacon beacon = deployAndRegisterBeacon();
        Modules memory modules_ = Modules({
            beacon: beacon,
            fees: fees,
            funding: funding,
            marginRatios: marginRatios,
            priceImpact: priceImpact,
            pricing: pricing
        });
        assertFalse(moduleRegistry.modules(IModuleRegistry.Module.Pricing, address(pricing)));
        assertFalse(moduleRegistry.modules(IModuleRegistry.Module.Funding, address(funding)));
        assertFalse(moduleRegistry.modules(IModuleRegistry.Module.Fees, address(fees)));
        assertFalse(moduleRegistry.modules(IModuleRegistry.Module.MarginRatios, address(marginRatios)));
        assertFalse(moduleRegistry.modules(IModuleRegistry.Module.PriceImpact, address(priceImpact)));

        vm.recordLogs();
        Perp perp = Perp(
            address(
                perpFactory.createPerp(
                    FEE_RECIPIENT, MARKET_NAME, MARKET_SYMBOL, MARKET_TOKEN_URI, modules_, EMA_WINDOW, bytes32("test")
                )
            )
        );
        Vm.Log[] memory logs = vm.getRecordedLogs();

        // perp state
        assert(perpFactory.perps(address(perp)));
        (
            IBeacon storedBeacon,
            IFees storedFees,
            IFunding storedFunding,
            IMarginRatios storedMarginRatios,
            IPriceImpact storedPriceImpact,
            IPricing storedPricing
        ) = perp.modules();
        assertEq(address(storedBeacon), address(beacon));
        assertEq(address(storedPricing), address(pricing));
        assertEq(address(storedFunding), address(funding));
        assertEq(address(storedFees), address(fees));
        assertEq(address(storedMarginRatios), address(marginRatios));
        assertEq(address(storedPriceImpact), address(priceImpact));
        assertEq(perp.EMA_WINDOW(), EMA_WINDOW);
        assertEq(perp.owner(), FEE_RECIPIENT);
        assertEq(perp.name(), MARKET_NAME);
        assertEq(perp.symbol(), MARKET_SYMBOL);
        assertEq(perp.tokenURI(1), MARKET_TOKEN_URI);
        assertEq(rates(perp).lastTouch, block.timestamp);

        // uniswap pool state
        PoolId poolId = perp.POOL_ID();
        (uint160 sqrtPriceX96,,,) = StateLibrary.getSlot0(poolManager, poolId);
        assertApproxEqAbs(sqrtPriceX96.fullMulDiv(sqrtPriceX96, Q96), INITIAL_INDEX, 2000);

        // balances
        // address currency0 = Currency.unwrap(perp.CURRENCY_0());
        // address currency1 = Currency.unwrap(perp.CURRENCY_1());
        // uint256 poolManagerCurrency0Balance = currency0.balanceOf(address(poolManager));
        // uint256 poolManagerCurrency1Balance = currency1.balanceOf(address(poolManager));
        // assertEq(poolManagerCurrency0Balance, currency0.totalSupply());
        // assertEq(poolManagerCurrency1Balance, currency1.totalSupply());
        // assertEq(LibClone.implementationOf(currency0), perpFactory.ACCOUNTING_TOKEN_IMPLEMENTATION());
        // assertEq(LibClone.implementationOf(currency1), perpFactory.ACCOUNTING_TOKEN_IMPLEMENTATION());
        // assertNotEq(currency0, perpFactory.ACCOUNTING_TOKEN_IMPLEMENTATION());
        // assertNotEq(currency1, perpFactory.ACCOUNTING_TOKEN_IMPLEMENTATION());
        // assertTrue(AccountingToken(currency0).isInitialized());
        // assertTrue(AccountingToken(currency1).isInitialized());
        // assertEq(logs[logs.length - 1].emitter, address(perpFactory));
        // assertEq(logs[logs.length - 1].topics[0], keccak256("PerpCreated(address)"));
    }

    function test_accountingTokenImplementation_cannotBeInitialized() public {
        address implementation = perpFactory.ACCOUNTING_TOKEN_IMPLEMENTATION();
        vm.expectRevert();
        AccountingToken(implementation).initialize(address(this));
    }

    function test_createPerp_allows_unregistered_beacon() public {
        IBeacon beacon = deployUnregisteredBeacon();
        Modules memory modules_ = Modules({
            beacon: beacon,
            fees: fees,
            funding: funding,
            marginRatios: marginRatios,
            priceImpact: priceImpact,
            pricing: pricing
        });

        Perp perp = Perp(
            address(
                perpFactory.createPerp(
                    FEE_RECIPIENT,
                    MARKET_NAME,
                    MARKET_SYMBOL,
                    MARKET_TOKEN_URI,
                    modules_,
                    EMA_WINDOW,
                    bytes32("unregistered-beacon")
                )
            )
        );

        (IBeacon storedBeacon,,,,,) = perp.modules();
        assertEq(address(storedBeacon), address(beacon));
    }

    function test_createPerp_allows_unregistered_modules() public {
        IBeacon beacon = deployAndRegisterBeacon();

        IPricing unregisteredPricing = IPricing(address(new Pricing()));
        IFunding unregisteredFunding = IFunding(address(new Funding()));
        IFees unregisteredFees = IFees(address(new Fees()));
        IMarginRatios unregisteredMarginRatios = IMarginRatios(address(new MarginRatios()));
        IPriceImpact unregisteredPriceImpact = IPriceImpact(address(new PriceImpact()));

        assertFalse(moduleRegistry.modules(IModuleRegistry.Module.Pricing, address(unregisteredPricing)));
        assertFalse(moduleRegistry.modules(IModuleRegistry.Module.Funding, address(unregisteredFunding)));
        assertFalse(moduleRegistry.modules(IModuleRegistry.Module.Fees, address(unregisteredFees)));
        assertFalse(moduleRegistry.modules(IModuleRegistry.Module.MarginRatios, address(unregisteredMarginRatios)));
        assertFalse(moduleRegistry.modules(IModuleRegistry.Module.PriceImpact, address(unregisteredPriceImpact)));
        Modules memory modules_ = Modules({
            beacon: beacon,
            fees: unregisteredFees,
            funding: unregisteredFunding,
            marginRatios: unregisteredMarginRatios,
            priceImpact: unregisteredPriceImpact,
            pricing: unregisteredPricing
        });

        Perp perp = Perp(
            address(
                perpFactory.createPerp(
                    FEE_RECIPIENT,
                    MARKET_NAME,
                    MARKET_SYMBOL,
                    MARKET_TOKEN_URI,
                    modules_,
                    EMA_WINDOW,
                    bytes32("unregistered-modules")
                )
            )
        );

        (
            ,
            IFees storedFees,
            IFunding storedFunding,
            IMarginRatios storedMarginRatios,
            IPriceImpact storedPriceImpact,
            IPricing storedPricing
        ) = perp.modules();
        assertEq(address(storedPricing), address(unregisteredPricing));
        assertEq(address(storedFunding), address(unregisteredFunding));
        assertEq(address(storedFees), address(unregisteredFees));
        assertEq(address(storedMarginRatios), address(unregisteredMarginRatios));
        assertEq(address(storedPriceImpact), address(unregisteredPriceImpact));
    }

    function test_createPerp_reverts_StartingPriceTooLow() public {
        uint256 sqrtIndexX96 = MIN_SQRT_PRICE_X96 - 1;
        uint256 indexX96 = sqrtIndexX96.fullMulDiv(sqrtIndexX96, Q96);
        IBeacon beacon = deployAndRegisterBeacon(indexX96);
        Modules memory modules_ = Modules({
            beacon: beacon,
            fees: fees,
            funding: funding,
            marginRatios: marginRatios,
            priceImpact: priceImpact,
            pricing: pricing
        });

        vm.expectRevert(IPerpFactory.StartingPriceTooLow.selector);
        perpFactory.createPerp(
            FEE_RECIPIENT, MARKET_NAME, MARKET_SYMBOL, MARKET_TOKEN_URI, modules_, EMA_WINDOW, bytes32("too-low")
        );
    }

    function test_createPerp_reverts_StartingPriceTooHigh() public {
        uint256 sqrtIndexX96 = MAX_SQRT_PRICE_X96 + 1;
        uint256 indexX96 = sqrtIndexX96.fullMulDivUp(sqrtIndexX96, Q96);
        IBeacon beacon = deployAndRegisterBeacon(indexX96);
        Modules memory modules_ = Modules({
            beacon: beacon,
            fees: fees,
            funding: funding,
            marginRatios: marginRatios,
            priceImpact: priceImpact,
            pricing: pricing
        });

        vm.expectRevert(IPerpFactory.StartingPriceTooHigh.selector);
        perpFactory.createPerp(
            FEE_RECIPIENT, MARKET_NAME, MARKET_SYMBOL, MARKET_TOKEN_URI, modules_, EMA_WINDOW, bytes32("too-high")
        );
    }

    function test_createPerp_reverts_EmaWindowTooLow() public {
        IBeacon beacon = deployAndRegisterBeacon();
        Modules memory modules_ = Modules({
            beacon: beacon,
            fees: fees,
            funding: funding,
            marginRatios: marginRatios,
            priceImpact: priceImpact,
            pricing: pricing
        });

        vm.expectRevert(IPerpFactory.EmaWindowTooLow.selector);
        perpFactory.createPerp(
            FEE_RECIPIENT, MARKET_NAME, MARKET_SYMBOL, MARKET_TOKEN_URI, modules_, 0, bytes32("ema-low")
        );
    }
}
