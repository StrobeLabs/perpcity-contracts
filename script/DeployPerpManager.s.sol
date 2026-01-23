// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {PerpManager} from "../src/PerpManager.sol";
import {IBeaconRegistry} from "@strobe/beacons/src/interfaces/IBeaconRegistry.sol";
import {IFees} from "../src/interfaces/modules/IFees.sol";
import {ILockupPeriod} from "../src/interfaces/modules/ILockupPeriod.sol";
import {IMarginRatios} from "../src/interfaces/modules/IMarginRatios.sol";
import {ISqrtPriceImpactLimit} from "../src/interfaces/modules/ISqrtPriceImpactLimit.sol";
import {Fees} from "../src/modules/upgradeable/Fees.sol";
import {Lockup} from "../src/modules/upgradeable/Lockup.sol";
import {MarginRatios} from "../src/modules/upgradeable/MarginRatios.sol";
import {SqrtPriceImpactLimit} from "../src/modules/upgradeable/SqrtPriceImpactLimit.sol";
import {LibClone} from "@solady/src/utils/LibClone.sol";
import {Script, console2} from "forge-std/Script.sol";

contract DeployPerpManager is Script {
    address public immutable OWNER = vm.envAddress("OWNER");
    IBeaconRegistry public immutable BEACON_REGISTRY = IBeaconRegistry(vm.envAddress("BEACON_REGISTRY"));

    function run() public {
        vm.startBroadcast();

        PerpManager perpManager = new PerpManager(msg.sender, BEACON_REGISTRY);
        console2.log("PerpManager: ", address(perpManager));

        Fees feesImpl = new Fees();
        address feesProxy = LibClone.deployERC1967(address(feesImpl));
        Fees(feesProxy).initialize(OWNER, address(perpManager));

        MarginRatios marginRatiosImpl = new MarginRatios();
        address marginRatiosProxy = LibClone.deployERC1967(address(marginRatiosImpl));
        MarginRatios(marginRatiosProxy).initialize(OWNER);

        Lockup lockupImpl = new Lockup();
        address lockupProxy = LibClone.deployERC1967(address(lockupImpl));
        Lockup(lockupProxy).initialize(OWNER);

        SqrtPriceImpactLimit sqrtPriceImpactLimitImpl = new SqrtPriceImpactLimit();
        address sqrtPriceImpactLimitProxy = LibClone.deployERC1967(address(sqrtPriceImpactLimitImpl));
        SqrtPriceImpactLimit(sqrtPriceImpactLimitProxy).initialize(OWNER);

        console2.log("Fees Proxy: ", feesProxy);
        console2.log("MarginRatios Proxy: ", marginRatiosProxy);
        console2.log("Lockup Proxy: ", lockupProxy);
        console2.log("SqrtPriceImpactLimit Proxy: ", sqrtPriceImpactLimitProxy);

        perpManager.registerFeesModule(IFees(feesProxy));
        perpManager.registerMarginRatiosModule(IMarginRatios(marginRatiosProxy));
        perpManager.registerLockupPeriodModule(ILockupPeriod(lockupProxy));
        perpManager.registerSqrtPriceImpactLimitModule(ISqrtPriceImpactLimit(sqrtPriceImpactLimitProxy));

        perpManager.transferOwnership(OWNER);

        vm.stopBroadcast();
    }
}
