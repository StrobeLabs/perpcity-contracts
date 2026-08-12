// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Script} from "forge-std/Script.sol";
import {ModuleRegistry} from "../src/ModuleRegistry.sol";
import {IModuleRegistry} from "../src/interfaces/IModuleRegistry.sol";
import {PerpFactory} from "../src/PerpFactory.sol";
import {PerpGuardHook} from "../src/PerpGuardHook.sol";
import {ProtocolFeeManager} from "../src/ProtocolFeeManager.sol";
import {AccountingToken} from "../src/AccountingToken.sol";
import {console2} from "forge-std/console2.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";

contract Deploy is Script {
    address public immutable OWNER = vm.envAddress("OWNER");
    uint256 public immutable MAX_PROTOCOL_FEE = vm.envUint("MAX_PROTOCOL_FEE");
    // beforeInitialize (0x2000) | beforeAddLiquidity (0x0800) | beforeRemoveLiquidity (0x0200)
    //   | beforeSwap (0x0080) | beforeDonate (0x0020). beforeInitialize gates pool creation to the factory (rd1-M-12).
    uint160 internal constant REQUIRED_HOOK_FLAGS = 0x2AA0;
    uint160 internal constant ALL_HOOK_MASK = (1 << 14) - 1;

    function run() public {
        vm.startBroadcast();

        ModuleRegistry moduleRegistry = new ModuleRegistry(msg.sender);

        // rd3-M-01: the production deploy no longer instantiates the reference (test) module implementations.
        // Real, independently-deployed and audited module addresses are supplied by the operator via the
        // environment, and only those are registered. The Perp/factory layer is module-agnostic by design;
        // the registry is an advisory allowlist (see rd1-L-06), so operators must point these at the modules
        // they actually intend to endorse for this deployment.
        address pricing = vm.envAddress("PRICING_MODULE");
        address funding = vm.envAddress("FUNDING_MODULE");
        address fees = vm.envAddress("FEES_MODULE");
        address marginRatios = vm.envAddress("MARGIN_RATIOS_MODULE");
        address priceImpact = vm.envAddress("PRICE_IMPACT_MODULE");

        moduleRegistry.registerModule(IModuleRegistry.Module.Pricing, pricing);
        moduleRegistry.registerModule(IModuleRegistry.Module.Funding, funding);
        moduleRegistry.registerModule(IModuleRegistry.Module.Fees, fees);
        moduleRegistry.registerModule(IModuleRegistry.Module.MarginRatios, marginRatios);
        moduleRegistry.registerModule(IModuleRegistry.Module.PriceImpact, priceImpact);

        moduleRegistry.transferOwnership(OWNER);

        AccountingToken accountingTokenImpl = new AccountingToken();
        ProtocolFeeManager protocolFeeManager = new ProtocolFeeManager(OWNER, MAX_PROTOCOL_FEE);

        address predictedFactory = vm.computeCreateAddress(msg.sender, vm.getNonce(msg.sender));
        (address perpGuardHookAddress, bytes32 hookSalt) = _findHookSalt(predictedFactory);

        PerpFactory perpFactory =
            new PerpFactory(address(accountingTokenImpl), protocolFeeManager, perpGuardHookAddress);
        require(address(perpFactory) == predictedFactory, "wrong predicted factory");

        PerpGuardHook perpGuardHook = new PerpGuardHook{salt: hookSalt}(address(perpFactory));
        require(address(perpGuardHook) == perpGuardHookAddress, "wrong guard hook address");
        require(perpGuardHook.PERP_FACTORY() == address(perpFactory), "wrong guard hook factory");

        console2.log("moduleRegistry", address(moduleRegistry));
        console2.log("pricing", pricing);
        console2.log("funding", funding);
        console2.log("fees", fees);
        console2.log("marginRatios", marginRatios);
        console2.log("priceImpact", priceImpact);
        console2.log("perpFactory", address(perpFactory));
        console2.log("perpGuardHook", address(perpGuardHook));
        console2.logBytes32(hookSalt);
        console2.log("protocolFeeManager", address(protocolFeeManager));

        vm.stopBroadcast();
    }

    function _findHookSalt(address factory) internal pure returns (address hook, bytes32 salt) {
        bytes32 initCodeHash = keccak256(abi.encodePacked(type(PerpGuardHook).creationCode, abi.encode(factory)));

        for (uint256 i; i < 1_000_000; ++i) {
            salt = bytes32(i);
            hook = vm.computeCreate2Address(salt, initCodeHash, CREATE2_FACTORY);

            if (uint160(hook) & ALL_HOOK_MASK == REQUIRED_HOOK_FLAGS) return (hook, salt);
        }

        revert("hook salt not found");
    }
}
