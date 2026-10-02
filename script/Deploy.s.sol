// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Script} from "forge-std/Script.sol";
import {ModuleRegistry} from "../src/ModuleRegistry.sol";
import {IModuleRegistry} from "../src/interfaces/IModuleRegistry.sol";
import {Perp} from "../src/Perp.sol";
import {PerpFactory} from "../src/PerpFactory.sol";
import {PerpGuardHook} from "../src/PerpGuardHook.sol";
import {ProtocolFeeManager} from "../src/ProtocolFeeManager.sol";
import {AccountingToken} from "../src/AccountingToken.sol";
import {Pricing} from "../test/mocks/Pricing.sol";
import {Funding} from "../test/mocks/Funding.sol";
import {Fees} from "../test/mocks/Fees.sol";
import {MarginRatios} from "../test/mocks/MarginRatios.sol";
import {PriceImpact} from "../test/mocks/PriceImpact.sol";
import {console2} from "forge-std/console2.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";

contract Deploy is Script {
    address public immutable OWNER = vm.envAddress("OWNER");
    uint256 public immutable MAX_PROTOCOL_FEE = vm.envUint("MAX_PROTOCOL_FEE");
    uint160 internal constant REQUIRED_HOOK_FLAGS = 0x0AA0;
    uint160 internal constant ALL_HOOK_MASK = (1 << 14) - 1;

    /// @notice Deploys the protocol, shared UUPS implementation, factory, and guard hook.
    /// @return perpFactory The factory used to create initialized market proxies.
    /// @return perpGuardHook The hook bound to that factory.
    /// @return perpImplementation The locked initial implementation for new markets.
    function run() public returns (PerpFactory perpFactory, PerpGuardHook perpGuardHook, Perp perpImplementation) {
        vm.startBroadcast();
        (, address broadcaster,) = vm.readCallers();

        ModuleRegistry moduleRegistry = new ModuleRegistry(broadcaster);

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

        perpImplementation = new Perp();

        address predictedFactory = vm.computeCreateAddress(broadcaster, vm.getNonce(broadcaster));
        (address perpGuardHookAddress, bytes32 hookSalt) = _findHookSalt(predictedFactory);

        perpFactory = new PerpFactory(
            address(accountingTokenImpl), protocolFeeManager, perpGuardHookAddress, address(perpImplementation)
        );
        require(address(perpFactory) == predictedFactory, "wrong predicted factory");

        perpGuardHook = new PerpGuardHook{salt: hookSalt}(address(perpFactory));
        require(address(perpGuardHook) == perpGuardHookAddress, "wrong guard hook address");
        require(perpGuardHook.PERP_FACTORY() == address(perpFactory), "wrong guard hook factory");

        console2.log("moduleRegistry", address(moduleRegistry));
        console2.log("pricing", address(pricing));
        console2.log("funding", address(funding));
        console2.log("fees", address(fees));
        console2.log("marginRatios", address(marginRatios));
        console2.log("priceImpact", address(priceImpact));
        console2.log("perpImplementation", address(perpImplementation));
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
