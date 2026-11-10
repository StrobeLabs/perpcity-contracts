// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

// Console output is intentional in deployment scripts and local test diagnostics.
/* solhint-disable no-console */

import { TimelockController } from "@openzeppelin/contracts/governance/TimelockController.sol";
import { console2 } from "forge-std/console2.sol";
import { AccountingToken } from "./../src/AccountingToken.sol";
import { IModuleRegistry } from "./../src/interfaces/IModuleRegistry.sol";
import { ModuleRegistry } from "./../src/ModuleRegistry.sol";
import { Fees } from "./../src/modules/Fees.sol";
import { Funding } from "./../src/modules/Funding.sol";
import { MarginRatios } from "./../src/modules/MarginRatios.sol";
import { PriceImpact } from "./../src/modules/PriceImpact.sol";
import { Pricing } from "./../src/modules/Pricing.sol";
import { Perp } from "./../src/Perp.sol";
import { PerpFactory } from "./../src/PerpFactory.sol";
import { PerpGuardHook } from "./../src/PerpGuardHook.sol";
import { ProtocolFeeManager } from "./../src/ProtocolFeeManager.sol";
import { WithdrawalController } from "./../src/WithdrawalController.sol";
import { BaseScript } from "./BaseScript.sol";

contract Deploy is BaseScript {
    address public immutable OWNER = vm.envAddress("OWNER");
    uint256 internal constant GOVERNOR_TIMELOCK_DELAY = 2 days;

    // Funding parameters, WAD-scaled.
    uint256 internal constant FUNDING_MAX_PER_DAY_PERCENT = 0.05e18;
    uint256 internal constant FUNDING_RATE_MULTIPLIER = 1e18;

    // Swap and liquidation fees, E6-scaled unless noted. With the protocol fee budgeted at MAX_PROTOCOL_FEE, the
    // worst-case swap fee is 1.86% (TRUST_ASSUMPTIONS.md section 2.4).
    uint24 internal constant CREATOR_FEE = 100;
    uint24 internal constant INSURANCE_FEE = 1000;
    uint24 internal constant LP_START_FEE = 5000;
    uint24 internal constant LP_TARGET_FEE = 100;
    uint128 internal constant LP_LIQUIDITY_DECAY = 15_000_000;
    uint24 internal constant LP_VOLATILITY_SCALER = 200_000;
    uint24 internal constant LP_MAX_FEE_MULTIPLIER = 1_500_000;
    uint256 internal constant TARGET_UTILIZATION = 0.8e18;
    uint256 internal constant SLOPE_BEFORE_TARGET = 0.00125e18;
    uint256 internal constant SLOPE_AFTER_TARGET = 0.45e18;
    uint24 internal constant LIQ_FEE = 5000;

    // Margin ratios, E6-scaled. The update delay must not exceed the governor timelock delay so swapping the
    // module cannot activate new ratios faster than an in-module update (see IMarginRatios LIVE SEMANTICS).
    uint48 internal constant MARGIN_RATIO_UPDATE_DELAY = 2 days;
    uint24 internal constant MAKER_INIT_RATIO = 1_000_000;
    uint24 internal constant MAKER_LIQ_RATIO = 900_000;
    uint24 internal constant MAKER_BACKSTOP_RATIO = 800_000;
    // Taker ratios satisfy TRUST_ASSUMPTIONS.md sections 2.1 and 2.2 for the fees above and PRICE_IMPACT_BOUND.
    uint24 internal constant TAKER_INIT_RATIO = 100_000;
    uint24 internal constant TAKER_LIQ_RATIO = 70_000;
    uint24 internal constant TAKER_BACKSTOP_RATIO = 40_000;

    // Price impact bound, WAD-scaled. Section 2.1 ties it to TAKER_LIQ_RATIO.
    uint256 internal constant PRICE_IMPACT_BOUND = 0.02e18;

    // Maximum mark premium over the index, WAD-scaled. Must stay strictly below 1e18. Kept at or below the taker
    // liquidation buffer (initial - liquidation - liquidation fee = 2.5%), TRUST_ASSUMPTIONS.md section 2.5.
    uint256 internal constant MAX_PREMIUM_RATIO = 0.02e18;

    uint160 internal constant REQUIRED_HOOK_FLAGS = 0x2AA0;
    uint160 internal constant ALL_HOOK_MASK = (1 << 14) - 1;

    /// @notice Deploys the modules, protocol contracts, Perp implementation, factory, and guard hook.
    /// @return perpFactory The factory new markets are created through.
    /// @return perpGuardHook The hook bound to that factory.
    /// @return perpImplementation The implementation new markets start on.
    function run()
        public
        broadcast
        returns (PerpFactory perpFactory, PerpGuardHook perpGuardHook, Perp perpImplementation)
    {
        (, address broadcaster,) = vm.readCallers();

        ModuleRegistry moduleRegistry = new ModuleRegistry(broadcaster);

        Pricing pricing = new Pricing(OWNER, MAX_PREMIUM_RATIO);
        Funding funding = new Funding(OWNER, FUNDING_MAX_PER_DAY_PERCENT, FUNDING_RATE_MULTIPLIER);
        Fees fees = new Fees(
            OWNER,
            CREATOR_FEE,
            INSURANCE_FEE,
            Fees.LpFeeConfig({
                startFee: LP_START_FEE,
                targetFee: LP_TARGET_FEE,
                liquidityDecay: LP_LIQUIDITY_DECAY,
                volatilityScaler: LP_VOLATILITY_SCALER,
                maxFeeMultiplier: LP_MAX_FEE_MULTIPLIER
            }),
            TARGET_UTILIZATION,
            SLOPE_BEFORE_TARGET,
            SLOPE_AFTER_TARGET,
            LIQ_FEE
        );
        MarginRatios marginRatios = new MarginRatios(
            OWNER,
            MARGIN_RATIO_UPDATE_DELAY,
            MarginRatios.Ratios({ init: MAKER_INIT_RATIO, liq: MAKER_LIQ_RATIO, backstop: MAKER_BACKSTOP_RATIO }),
            MarginRatios.Ratios({ init: TAKER_INIT_RATIO, liq: TAKER_LIQ_RATIO, backstop: TAKER_BACKSTOP_RATIO })
        );
        PriceImpact priceImpact = new PriceImpact(OWNER, PRICE_IMPACT_BOUND);

        moduleRegistry.registerModule(IModuleRegistry.Module.Pricing, address(pricing));
        moduleRegistry.registerModule(IModuleRegistry.Module.Funding, address(funding));
        moduleRegistry.registerModule(IModuleRegistry.Module.Fees, address(fees));
        moduleRegistry.registerModule(IModuleRegistry.Module.MarginRatios, address(marginRatios));
        moduleRegistry.registerModule(IModuleRegistry.Module.PriceImpact, address(priceImpact));

        moduleRegistry.transferOwnership(OWNER);

        AccountingToken accountingTokenImpl = new AccountingToken();
        WithdrawalController withdrawalControllerImpl = new WithdrawalController();
        // Deployed before predicting the factory address so the nonce prediction holds.
        perpImplementation = new Perp();

        // PerpCity's own market governor: OWNER may propose and cancel, execution is open (anyone may execute
        // a matured operation), and no optional external admin is granted - the timelock administers itself,
        // so role changes must pass through the delay. Passed as `governor` when creating PerpCity markets;
        // independent creators supply their own.
        address[] memory proposers = new address[](1);
        proposers[0] = OWNER;
        address[] memory executors = new address[](1);
        executors[0] = address(0);
        TimelockController marketGovernor =
            new TimelockController(GOVERNOR_TIMELOCK_DELAY, proposers, executors, address(0));
        ProtocolFeeManager protocolFeeManager = new ProtocolFeeManager(OWNER);

        address predictedFactory = vm.computeCreateAddress(broadcaster, vm.getNonce(broadcaster));
        (address perpGuardHookAddress, bytes32 hookSalt) = _findHookSalt(predictedFactory);

        perpFactory = new PerpFactory(
            address(accountingTokenImpl),
            protocolFeeManager,
            perpGuardHookAddress,
            address(withdrawalControllerImpl),
            address(perpImplementation)
        );
        require(address(perpFactory) == predictedFactory, "wrong predicted factory");

        perpGuardHook = new PerpGuardHook{ salt: hookSalt }(address(perpFactory));
        require(address(perpGuardHook) == perpGuardHookAddress, "wrong guard hook address");
        require(perpGuardHook.PERP_FACTORY() == address(perpFactory), "wrong guard hook factory");

        console2.log("moduleRegistry", address(moduleRegistry));
        console2.log("pricing", address(pricing));
        console2.log("funding", address(funding));
        console2.log("fees", address(fees));
        console2.log("marginRatios", address(marginRatios));
        console2.log("priceImpact", address(priceImpact));
        console2.log("withdrawalControllerImpl", address(withdrawalControllerImpl));
        console2.log("perpImplementation", address(perpImplementation));
        console2.log("marketGovernor", address(marketGovernor));
        console2.log("perpFactory", address(perpFactory));
        console2.log("perpGuardHook", address(perpGuardHook));
        console2.logBytes32(hookSalt);
        console2.log("protocolFeeManager", address(protocolFeeManager));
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
