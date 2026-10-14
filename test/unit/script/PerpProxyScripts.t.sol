// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../Base.sol";
import {Perp} from "src/Perp.sol";
import {PerpFactory} from "src/PerpFactory.sol";
import {PerpGuardHook} from "src/PerpGuardHook.sol";
import {WithdrawalController} from "src/WithdrawalController.sol";
import {Modules} from "src/libraries/Structs.sol";
import {PerpV2} from "../../mocks/PerpV2.sol";
import {Deploy} from "../../../script/Deploy.s.sol";
import {DeployPerpProxy} from "../../../script/DeployPerpProxy.s.sol";
import {UpgradePerpProxy} from "../../../script/UpgradePerpProxy.s.sol";
import {SetPerpImplementation} from "../../../script/SetPerpImplementation.s.sol";
import {Ownable} from "solady/src/auth/Ownable.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";

contract PerpProxyScriptsTest is Base {
    PerpV2 internal nextImplementation;

    function setUp() public override {
        super.setUp();
        // Scripts broadcast from the test transaction's origin, so markets they must own are created for it.
        perp = Perp(
            perpFactory.createPerp(
                tx.origin, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
            )
        );
        nextImplementation = new PerpV2();
    }

    function test_deploy_BindsFactoryHookAndImplementation() public {
        vm.setEnv("OWNER", vm.toString(users.owner));
        (PerpFactory factory, PerpGuardHook hook, Perp implementation) = (new Deploy()).run();

        assertEq(factory.perpImplementation(), address(implementation));
        assertEq(factory.PERP_GUARD_HOOK(), address(hook));
        assertEq(hook.PERP_FACTORY(), address(factory));
        assertEq(implementation.proxiableUUID(), ERC1967Utils.IMPLEMENTATION_SLOT);

        Perp market = Perp(
            factory.createPerp(
                users.perpOwner,
                address(marketGovernor),
                modules,
                EMA_WINDOW,
                LATENCY,
                PERP_SALT,
                openWithdrawalConfig()
            )
        );
        assertEq(implementationOf(address(market)), address(implementation));
        assertEq(hook.perps(market.poolId()), address(market));
    }

    function test_deployPerpProxy_CreatesMarketFromEnvironment() public {
        vm.setEnv("PERP_FACTORY", vm.toString(address(perpFactory)));
        vm.setEnv("PERP_OWNER", vm.toString(users.perpOwner));
        vm.setEnv("PERP_GOVERNOR", vm.toString(address(marketGovernor)));
        vm.setEnv("BEACON", vm.toString(address(modules.beacon)));
        vm.setEnv("FEES_MODULE", vm.toString(address(modules.fees)));
        vm.setEnv("FUNDING_MODULE", vm.toString(address(modules.funding)));
        vm.setEnv("MARGIN_RATIOS_MODULE", vm.toString(address(modules.marginRatios)));
        vm.setEnv("PRICE_IMPACT_MODULE", vm.toString(address(modules.priceImpact)));
        vm.setEnv("PRICING_MODULE", vm.toString(address(modules.pricing)));
        vm.setEnv("EMA_WINDOW", "300");
        vm.setEnv("LATENCY", "3600");
        vm.setEnv("PERP_SALT", vm.toString(bytes32("script-market")));
        vm.setEnv("WITHDRAWAL_CAPACITY", "20000000000");
        vm.setEnv("WITHDRAWAL_REFILL_PER_SECOND", "50000000");
        vm.setEnv("CHALLENGE_WINDOW", "3600");

        (address proxy, address implementation) = (new DeployPerpProxy()).run();
        Perp market = Perp(proxy);

        assertEq(implementation, perpFactory.perpImplementation());
        assertEq(implementationOf(proxy), implementation);
        assertEq(market.owner(), users.perpOwner);
        assertEq(market.governor(), address(marketGovernor));
        assertEq(market.emaWindow(), 300);
        assertEq(market.latency(), 3600);
        Modules memory stored = market.modules();
        assertEq(address(stored.beacon), address(modules.beacon));
        assertEq(address(stored.fees), address(modules.fees));
        assertEq(address(stored.funding), address(modules.funding));
        assertEq(address(stored.marginRatios), address(modules.marginRatios));
        assertEq(address(stored.priceImpact), address(modules.priceImpact));
        assertEq(address(stored.pricing), address(modules.pricing));
        WithdrawalController controller = WithdrawalController(market.withdrawalController());
        assertEq(controller.perp(), proxy);
        assertEq(controller.challengeWindow(), 3600);
        (uint128 capacity, uint128 available, uint128 refillPerSecond,) = controller.rateLimit();
        assertEq(capacity, 20_000e6);
        assertEq(available, 20_000e6);
        assertEq(refillPerSecond, 50e6);
        assertEq(PerpGuardHook(TEST_PERP_GUARD_HOOK).perps(market.poolId()), proxy);
        (, uint160 sqrtPrice,,) = market.poolState();
        assertGt(sqrtPrice, 0);
    }

    function test_upgradePerpProxy_UpgradesEveryOwnedMarket() public {
        Perp second = Perp(
            perpFactory.createPerp(
                tx.origin,
                address(marketGovernor),
                modules,
                EMA_WINDOW,
                LATENCY,
                bytes32("second"),
                openWithdrawalConfig()
            )
        );
        address[] memory proxies = new address[](2);
        proxies[0] = address(perp);
        proxies[1] = address(second);

        (new UpgradePerpProxy()).run(proxies, address(nextImplementation), abi.encodeCall(PerpV2.initializeV2, (99)));

        assertEq(implementationOf(address(perp)), address(nextImplementation));
        assertEq(implementationOf(address(second)), address(nextImplementation));
        assertEq(PerpV2(address(perp)).migrationValue(), 99);
        assertEq(PerpV2(address(second)).migrationValue(), 99);
        assertEq(perp.owner(), tx.origin);
    }

    function test_upgradePerpProxy_Reverts_NotOwner() public {
        Perp foreign = createPerp(modules);
        address[] memory proxies = new address[](1);
        proxies[0] = address(foreign);
        UpgradePerpProxy script = new UpgradePerpProxy();

        vm.expectRevert(Ownable.Unauthorized.selector);
        script.run(proxies, address(nextImplementation), "");
        assertEq(implementationOf(address(foreign)), perpFactory.perpImplementation());
    }

    function test_setPerpImplementation_RepointsFactory() public {
        address original = perpFactory.perpImplementation();
        vm.prank(users.owner);
        protocolFeeManager.transferOwnership(tx.origin);

        (new SetPerpImplementation()).run(address(perpFactory), address(nextImplementation));
        assertEq(perpFactory.perpImplementation(), address(nextImplementation));

        address deployed = (new SetPerpImplementation()).deployAndSet(address(perpFactory));
        assertEq(perpFactory.perpImplementation(), deployed);
        assertEq(Perp(deployed).proxiableUUID(), ERC1967Utils.IMPLEMENTATION_SLOT);
        // Repointing the factory only affects markets created from now on.
        assertEq(implementationOf(address(perp)), original);
    }
}
