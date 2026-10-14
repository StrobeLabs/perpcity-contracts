// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "src/Perp.sol";
import {PerpFactory} from "src/PerpFactory.sol";
import {IPerpFactory} from "src/interfaces/IPerpFactory.sol";
import {PerpGuardHook} from "src/PerpGuardHook.sol";
import {WithdrawalController} from "src/WithdrawalController.sol";
import {Modules} from "src/libraries/Structs.sol";
import {PerpV2} from "../../mocks/PerpV2.sol";
import {DeployProtocol} from "../../../scripts/solidity/DeployProtocol.s.sol";
import {DeployPerpProxy} from "../../../scripts/solidity/DeployPerpProxy.s.sol";
import {UpgradePerpProxy} from "../../../scripts/solidity/UpgradePerpProxy.s.sol";
import {SetPerpImplementation} from "../../../scripts/solidity/SetPerpImplementation.s.sol";
import {Ownable} from "solady/src/auth/Ownable.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";

contract PerpProxyScriptsTest is Base {
    address internal scriptBroadcaster;
    Perp internal perp;
    PerpV2 internal nextImplementation;

    function setUp() public override {
        super.setUp();
        scriptBroadcaster = makeAddr("script-broadcaster");
        vm.setEnv("ETH_FROM", vm.toString(scriptBroadcaster));
        perp = Perp(
            PERP_FACTORY.createPerp(
                scriptBroadcaster,
                address(marketGovernor),
                modules,
                EMA_WINDOW,
                LATENCY,
                PERP_SALT,
                openWithdrawalConfig()
            )
        );
        nextImplementation = new PerpV2();
    }

    function test_deploy_BindsFactoryHookAndImplementation() public {
        vm.setEnv("OWNER", vm.toString(CORE_OWNER));
        vm.setNonce(scriptBroadcaster, 7);
        (PerpFactory factory, PerpGuardHook hook, Perp implementation) = (new DeployProtocol()).run();

        assertEq(factory.perpImplementation(), address(implementation));
        assertEq(factory.PERP_GUARD_HOOK(), address(hook));
        assertEq(hook.PERP_FACTORY(), address(factory));
        assertEq(implementation.proxiableUUID(), ERC1967Utils.IMPLEMENTATION_SLOT);

        Perp market = Perp(
            factory.createPerp(
                PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
            )
        );
        assertEq(_implementation(address(market)), address(implementation));
        assertEq(hook.perps(market.poolId()), address(market));
    }

    function test_deployPerpProxy_CreatesMarketFromEnvironment() public {
        vm.setEnv("PERP_FACTORY", vm.toString(address(PERP_FACTORY)));
        vm.setEnv("PERP_OWNER", vm.toString(PERP_OWNER));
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

        assertEq(implementation, PERP_FACTORY.perpImplementation());
        assertEq(_implementation(proxy), implementation);
        assertEq(market.owner(), PERP_OWNER);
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
            PERP_FACTORY.createPerp(
                scriptBroadcaster,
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

        assertEq(_implementation(address(perp)), address(nextImplementation));
        assertEq(_implementation(address(second)), address(nextImplementation));
        assertEq(PerpV2(address(perp)).migrationValue(), 99);
        assertEq(PerpV2(address(second)).migrationValue(), 99);
        assertEq(perp.owner(), scriptBroadcaster);
    }

    function test_upgradePerpProxy_Reverts_NotOwner() public {
        Perp foreign = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER,
                address(marketGovernor),
                modules,
                EMA_WINDOW,
                LATENCY,
                bytes32("foreign"),
                openWithdrawalConfig()
            )
        );
        address[] memory proxies = new address[](1);
        proxies[0] = address(foreign);
        UpgradePerpProxy script = new UpgradePerpProxy();

        vm.expectRevert(Ownable.Unauthorized.selector);
        script.run(proxies, address(nextImplementation), "");
        assertEq(_implementation(address(foreign)), PERP_FACTORY.perpImplementation());
    }

    function test_setPerpImplementation_RepointsFactory() public {
        address original = PERP_FACTORY.perpImplementation();
        vm.prank(CORE_OWNER);
        PROTOCOL_FEE_MANAGER.transferOwnership(scriptBroadcaster);

        (new SetPerpImplementation()).run(address(PERP_FACTORY), address(nextImplementation));
        assertEq(PERP_FACTORY.perpImplementation(), address(nextImplementation));

        // Repointing the factory only affects markets created from now on.
        assertEq(_implementation(address(perp)), original);
    }

    function test_setPerpImplementation_Reverts_NotProtocolOwner() public {
        SetPerpImplementation script = new SetPerpImplementation();
        vm.expectRevert(IPerpFactory.NotProtocolOwner.selector);
        script.run(address(PERP_FACTORY), address(nextImplementation));
        assertEq(PERP_FACTORY.perpImplementation(), _implementation(address(perp)));
    }

    function test_upgradePerpProxy_Reverts_EmptyBatch() public {
        UpgradePerpProxy script = new UpgradePerpProxy();
        vm.expectRevert("no proxies");
        script.run(new address[](0), address(nextImplementation), "");
    }

    function test_upgradePerpProxy_Reverts_NotProxy() public {
        UpgradePerpProxy script = new UpgradePerpProxy();
        address[] memory proxies = new address[](1);
        proxies[0] = address(nextImplementation);
        vm.expectRevert("not an ERC-1967 proxy");
        script.run(proxies, address(nextImplementation), "");
    }

    function _implementation(address proxy) internal view returns (address) {
        return address(uint160(uint256(vm.load(proxy, ERC1967Utils.IMPLEMENTATION_SLOT))));
    }
}
