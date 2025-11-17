// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {PerpManager} from "../src/PerpManager.sol";
import {Fees} from "../src/modules/Fees.sol";

import {IBeaconRegistry} from "../src/interfaces/beacons/IBeaconRegistry.sol";
import {Lockup} from "../src/modules/Lockup.sol";
import {MarginRatios} from "../src/modules/MarginRatios.sol";
import {SqrtPriceImpactLimit} from "../src/modules/SqrtPriceImpactLimit.sol";
import {Script, console2} from "forge-std/Script.sol";

contract DeployPerpManager is Script {
    address public immutable OWNER = vm.envAddress("OWNER");
    IBeaconRegistry public immutable BEACON_REGISTRY = IBeaconRegistry(vm.envAddress("BEACON_REGISTRY"));

    function run() public {
        vm.startBroadcast();

        PerpManager perpManager = new PerpManager(OWNER, BEACON_REGISTRY);
        console2.log("PerpManager: ", address(perpManager));

        Fees fees = new Fees(address(perpManager));
        MarginRatios marginRatios = new MarginRatios();
        Lockup lockup = new Lockup();
        SqrtPriceImpactLimit sqrtPriceImpactLimit = new SqrtPriceImpactLimit();
        console2.log("Fees: ", address(fees));
        console2.log("MarginRatios: ", address(marginRatios));
        console2.log("Lockup: ", address(lockup));
        console2.log("SqrtPriceImpactLimit: ", address(sqrtPriceImpactLimit));

        perpManager.registerFeesModule(fees);
        perpManager.registerMarginRatiosModule(marginRatios);
        perpManager.registerLockupPeriodModule(lockup);
        perpManager.registerSqrtPriceImpactLimitModule(sqrtPriceImpactLimit);

        vm.stopBroadcast();
    }
}
