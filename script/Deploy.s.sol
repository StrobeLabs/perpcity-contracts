// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Script} from "forge-std/Script.sol";
import {ModuleRegistry} from "../src/ModuleRegistry.sol";
import {IModuleRegistry} from "../src/interfaces/IModuleRegistry.sol";
import {PerpFactory} from "../src/PerpFactory.sol";
import {ProtocolFeeManager} from "../src/ProtocolFeeManager.sol";
import {AccountingToken} from "../src/AccountingToken.sol";
import {Pricing} from "../src/modules/Pricing.sol";
import {Funding} from "../src/modules/Funding.sol";
import {Fees} from "../src/modules/Fees.sol";
import {MarginRatios} from "../src/modules/MarginRatios.sol";
import {PriceImpact} from "../src/modules/PriceImpact.sol";
import {console2} from "forge-std/console2.sol";

contract Deploy is Script {
    address public immutable OWNER = vm.envAddress("OWNER");
    uint256 public immutable MAX_PROTOCOL_FEE = vm.envUint("MAX_PROTOCOL_FEE");

    function run() public {
        vm.startBroadcast();

        ModuleRegistry moduleRegistry = new ModuleRegistry(msg.sender);

        Pricing pricing = new Pricing();
        Funding funding = new Funding();
        Fees fees = new Fees();
        MarginRatios marginRatios = new MarginRatios();
        PriceImpact priceImpact = new PriceImpact();

        moduleRegistry.registerModule(IModuleRegistry.Module.Pricing, address(pricing));
        moduleRegistry.registerModule(IModuleRegistry.Module.Funding, address(funding));
        moduleRegistry.registerModule(IModuleRegistry.Module.Fees, address(fees));
        moduleRegistry.registerModule(IModuleRegistry.Module.MarginRatios, address(marginRatios));
        moduleRegistry.registerModule(IModuleRegistry.Module.PriceImpact, address(priceImpact));

        moduleRegistry.transferOwnership(OWNER);

        AccountingToken accountingTokenImpl = new AccountingToken();
        ProtocolFeeManager protocolFeeManager = new ProtocolFeeManager(OWNER, MAX_PROTOCOL_FEE);
        PerpFactory perpFactory = new PerpFactory(address(accountingTokenImpl), protocolFeeManager);

        console2.log("moduleRegistry", address(moduleRegistry));
        console2.log("pricing", address(pricing));
        console2.log("funding", address(funding));
        console2.log("fees", address(fees));
        console2.log("marginRatios", address(marginRatios));
        console2.log("priceImpact", address(priceImpact));
        console2.log("perpFactory", address(perpFactory));
        console2.log("protocolFeeManager", address(protocolFeeManager));

        vm.stopBroadcast();
    }
}
