// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {BaseScript} from "./BaseScript.sol";
import {PerpFactory} from "../src/PerpFactory.sol";
import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";
import {IFees} from "../src/interfaces/modules/IFees.sol";
import {IFunding} from "../src/interfaces/modules/IFunding.sol";
import {IMarginRatios} from "../src/interfaces/modules/IMarginRatios.sol";
import {IPriceImpact} from "../src/interfaces/modules/IPriceImpact.sol";
import {IPricing} from "../src/interfaces/modules/IPricing.sol";
import {Modules, WithdrawalConfig} from "../src/libraries/Structs.sol";
import {SafeCastLib} from "solady/src/utils/SafeCastLib.sol";

/// @dev See .env.example for configuration and TRUST_ASSUMPTIONS.md 3.5 for withdrawal limits.
contract DeployPerpProxy is BaseScript {
    using SafeCastLib for uint256;

    /// @notice Creates the market described by the environment.
    /// @return proxy The new market.
    /// @return implementation The implementation it was created on.
    function run() public broadcast returns (address proxy, address implementation) {
        PerpFactory factory = PerpFactory(vm.envAddress("PERP_FACTORY"));
        Modules memory modules = Modules({
            beacon: IBeacon(vm.envAddress("BEACON")),
            fees: IFees(vm.envAddress("FEES_MODULE")),
            funding: IFunding(vm.envAddress("FUNDING_MODULE")),
            marginRatios: IMarginRatios(vm.envAddress("MARGIN_RATIOS_MODULE")),
            priceImpact: IPriceImpact(vm.envAddress("PRICE_IMPACT_MODULE")),
            pricing: IPricing(vm.envAddress("PRICING_MODULE"))
        });
        WithdrawalConfig memory withdrawalConfig = WithdrawalConfig({
            capacity: vm.envUint("WITHDRAWAL_CAPACITY").toUint128(),
            refillPerSecond: vm.envUint("WITHDRAWAL_REFILL_PER_SECOND").toUint128(),
            challengeWindow: vm.envUint("CHALLENGE_WINDOW").toUint48()
        });
        uint24 emaWindow = vm.envUint("EMA_WINDOW").toUint24();
        uint32 latency = vm.envUint("LATENCY").toUint32();
        address owner = vm.envAddress("PERP_OWNER");
        address governor = vm.envAddress("PERP_GOVERNOR");
        bytes32 salt = vm.envBytes32("PERP_SALT");
        implementation = factory.perpImplementation();

        proxy = factory.createPerp(owner, governor, modules, emaWindow, latency, salt, withdrawalConfig);
    }
}
