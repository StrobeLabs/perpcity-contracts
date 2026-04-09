// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../Base.sol";
import {Vm} from "forge-std/Vm.sol";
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
        assertFalse(moduleRegistry.modules(IModuleRegistry.Module.Pricing, address(pricing)));
        assertFalse(moduleRegistry.modules(IModuleRegistry.Module.Funding, address(funding)));
        assertFalse(moduleRegistry.modules(IModuleRegistry.Module.Fees, address(fees)));
        assertFalse(moduleRegistry.modules(IModuleRegistry.Module.MarginRatios, address(marginRatios)));
        assertFalse(moduleRegistry.modules(IModuleRegistry.Module.PriceImpact, address(priceImpact)));

        vm.recordLogs();
        Perp perp = Perp(
            address(
                perpFactory.createPerp(
                    beacon, pricing, funding, fees, marginRatios, priceImpact, EMA_WINDOW, FEE_RECIPIENT, name, symbol
                )
            )
        );
        Vm.Log[] memory logs = vm.getRecordedLogs();

        // perp state
        assert(perpFactory.perps(perp));
        assertEq(address(perp.PROTOCOL_FEE_TREASURY()), address(protocolFeeTreasury));
        assertEq(address(perp.BEACON()), address(beacon));
        assertEq(address(perp.PRICING()), address(pricing));
        assertEq(address(perp.FUNDING()), address(funding));
        assertEq(address(perp.FEES()), address(fees));
        assertEq(address(perp.MARGIN_RATIOS()), address(marginRatios));
        assertEq(address(perp.PRICE_IMPACT()), address(priceImpact));
        assertEq(perp.EMA_WINDOW(), EMA_WINDOW);
        assertEq(perp.feeRecipient(), FEE_RECIPIENT);
        assertEq(perp.name(), name);
        assertEq(perp.symbol(), symbol);
        assertEq(rates(perp).emaAmmPriceX96, INITIAL_INDEX);
        assertEq(rates(perp).emaIndexX96, INITIAL_INDEX);
        assertEq(rates(perp).lastTouch, block.timestamp);

        // uniswap pool state
        PoolId poolId = perp.POOL_ID();
        (uint160 sqrtPriceX96,,,) = StateLibrary.getSlot0(poolManager, poolId);
        assertApproxEqAbs(sqrtPriceX96.fullMulDiv(sqrtPriceX96, Q96), INITIAL_INDEX, 2000);

        // balances
        address currency0 = Currency.unwrap(perp.CURRENCY_0());
        address currency1 = Currency.unwrap(perp.CURRENCY_1());
        uint256 poolManagerCurrency0Balance = currency0.balanceOf(address(poolManager));
        uint256 poolManagerCurrency1Balance = currency1.balanceOf(address(poolManager));
        assertEq(poolManagerCurrency0Balance, currency0.totalSupply());
        assertEq(poolManagerCurrency1Balance, currency1.totalSupply());
        assertEq(LibClone.implementationOf(currency0), perpFactory.ACCOUNTING_TOKEN_IMPLEMENTATION());
        assertEq(LibClone.implementationOf(currency1), perpFactory.ACCOUNTING_TOKEN_IMPLEMENTATION());
        assertNotEq(currency0, perpFactory.ACCOUNTING_TOKEN_IMPLEMENTATION());
        assertNotEq(currency1, perpFactory.ACCOUNTING_TOKEN_IMPLEMENTATION());
        assertTrue(AccountingToken(currency0).isInitialized());
        assertTrue(AccountingToken(currency1).isInitialized());
        assertEq(logs[logs.length - 1].emitter, address(perpFactory));
        assertEq(logs[logs.length - 1].topics[0], keccak256("PerpCreated(address)"));
    }

    function test_accountingTokenImplementation_cannotBeInitialized() public {
        address implementation = perpFactory.ACCOUNTING_TOKEN_IMPLEMENTATION();
        vm.expectRevert();
        AccountingToken(implementation).initialize(address(this));
    }

    function test_createPerp_allows_unregistered_beacon() public {
        IBeacon beacon = deployUnregisteredBeacon();

        Perp perp = Perp(
            address(
                perpFactory.createPerp(
                    beacon, pricing, funding, fees, marginRatios, priceImpact, EMA_WINDOW, FEE_RECIPIENT, name, symbol
                )
            )
        );

        assertEq(address(perp.BEACON()), address(beacon));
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

        Perp perp = Perp(
            address(
                perpFactory.createPerp(
                    beacon,
                    unregisteredPricing,
                    unregisteredFunding,
                    unregisteredFees,
                    unregisteredMarginRatios,
                    unregisteredPriceImpact,
                    EMA_WINDOW,
                    FEE_RECIPIENT,
                    name,
                    symbol
                )
            )
        );

        assertEq(address(perp.PRICING()), address(unregisteredPricing));
        assertEq(address(perp.FUNDING()), address(unregisteredFunding));
        assertEq(address(perp.FEES()), address(unregisteredFees));
        assertEq(address(perp.MARGIN_RATIOS()), address(unregisteredMarginRatios));
        assertEq(address(perp.PRICE_IMPACT()), address(unregisteredPriceImpact));
    }

    function test_createPerp_reverts_StartingPriceTooLow() public {
        uint256 sqrtIndexX96 = MIN_SQRT_PRICE_X96 - 1;
        uint256 indexX96 = sqrtIndexX96.fullMulDiv(sqrtIndexX96, Q96);
        IBeacon beacon = deployAndRegisterBeacon(indexX96);

        vm.expectRevert(IPerpFactory.StartingPriceTooLow.selector);
        perpFactory.createPerp(
            beacon, pricing, funding, fees, marginRatios, priceImpact, EMA_WINDOW, FEE_RECIPIENT, name, symbol
        );
    }

    function test_createPerp_reverts_StartingPriceTooHigh() public {
        uint256 sqrtIndexX96 = MAX_SQRT_PRICE_X96 + 1;
        uint256 indexX96 = sqrtIndexX96.fullMulDivUp(sqrtIndexX96, Q96);
        IBeacon beacon = deployAndRegisterBeacon(indexX96);

        vm.expectRevert(IPerpFactory.StartingPriceTooHigh.selector);
        perpFactory.createPerp(
            beacon, pricing, funding, fees, marginRatios, priceImpact, EMA_WINDOW, FEE_RECIPIENT, name, symbol
        );
    }

    function test_createPerp_reverts_EmaWindowTooLow() public {
        IBeacon beacon = deployAndRegisterBeacon();

        vm.expectRevert(IPerpFactory.EmaWindowTooLow.selector);
        perpFactory.createPerp(
            beacon, pricing, funding, fees, marginRatios, priceImpact, 0, FEE_RECIPIENT, name, symbol
        );
    }
}
