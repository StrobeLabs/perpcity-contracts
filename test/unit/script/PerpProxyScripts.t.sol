// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { ExitRateLimit } from "src/libraries/Structs.sol";
import { SafeCastLib } from "solady/src/utils/SafeCastLib.sol";

import { ERC1967Utils } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import { Ownable } from "solady/src/auth/Ownable.sol";
import { Perp } from "src/Perp.sol";
import { PerpFactory } from "src/PerpFactory.sol";
import { PerpGuardHook } from "src/PerpGuardHook.sol";
import { WithdrawalController } from "src/WithdrawalController.sol";

import { Deploy } from "../../../script/Deploy.s.sol";
import { DeployPerpProxy } from "../../../script/DeployPerpProxy.s.sol";
import { SetPerpImplementation } from "../../../script/SetPerpImplementation.s.sol";
import { UpgradePerpProxy } from "../../../script/UpgradePerpProxy.s.sol";
import { Base } from "../../Base.sol";
import { PerpV2 } from "../../mocks/PerpV2.sol";

contract PerpProxyScriptsTest is Base {
    using SafeCastLib for *;

    // salt of the second market the scripts' broadcaster owns
    bytes32 internal constant SECOND_PERP_SALT = bytes32("second");

    // market configuration DeployPerpProxy reads from the environment
    bytes32 internal constant SCRIPT_PERP_SALT = bytes32("script-market");
    uint24 internal constant SCRIPT_EMA_WINDOW = 5 minutes;
    uint32 internal constant SCRIPT_LATENCY = 1 hours;
    uint128 internal constant SCRIPT_WITHDRAWAL_CAPACITY = 20_000e6;
    uint128 internal constant SCRIPT_REFILL_PER_SECOND = 50e6;
    uint48 internal constant SCRIPT_CHALLENGE_WINDOW = 1 hours;

    PerpV2 internal nextImplementation;

    function setUp() public override {
        super.setUp();
        // Scripts broadcast from the test transaction's origin, so markets they must own are created for it.
        perp = _createOriginPerp(PERP_SALT);
        nextImplementation = new PerpV2();
    }

    // Reverts

    function test_upgradePerpProxy_Reverts_NotOwner() public {
        Perp foreign = createPerp(modules);
        address[] memory proxies = new address[](1);
        proxies[0] = address(foreign);
        UpgradePerpProxy script = new UpgradePerpProxy();

        vm.expectRevert(Ownable.Unauthorized.selector);
        script.run(proxies, address(nextImplementation), "");
    }

    // Happy paths

    function test_deploy_BindsFactoryHookAndImplementation() public {
        vm.setEnv("OWNER", vm.toString(users.owner));
        (PerpFactory factory, PerpGuardHook hook, Perp implementation) = (new Deploy()).run();

        assertEq(factory.perpImplementation(), address(implementation));
        assertEq(factory.PERP_GUARD_HOOK(), address(hook));
        assertEq(hook.PERP_FACTORY(), address(factory));
        assertEq(implementation.proxiableUUID(), ERC1967Utils.IMPLEMENTATION_SLOT);

        vm.prank(users.perpOwner);
        Perp proxyPerp = Perp(
            factory.createPerp(
                users.perpOwner, address(governor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
            )
        );
        assertEq(implementationOf(address(proxyPerp)), address(implementation));
        assertEq(hook.perps(proxyPerp.poolId()), address(proxyPerp));
    }

    function test_deployPerpProxy_CreatesPerpFromEnvironment() public {
        vm.setEnv("PERP_FACTORY", vm.toString(address(perpFactory)));
        vm.setEnv("PERP_OWNER", vm.toString(users.perpOwner));
        vm.setEnv("PERP_GOVERNOR", vm.toString(address(governor)));
        vm.setEnv("BEACON", vm.toString(address(modules.beacon)));
        vm.setEnv("FEES_MODULE", vm.toString(address(modules.fees)));
        vm.setEnv("FUNDING_MODULE", vm.toString(address(modules.funding)));
        vm.setEnv("MARGIN_RATIOS_MODULE", vm.toString(address(modules.marginRatios)));
        vm.setEnv("PRICE_IMPACT_MODULE", vm.toString(address(modules.priceImpact)));
        vm.setEnv("PRICING_MODULE", vm.toString(address(modules.pricing)));
        vm.setEnv("EMA_WINDOW", vm.toString(uint256(SCRIPT_EMA_WINDOW)));
        vm.setEnv("LATENCY", vm.toString(uint256(SCRIPT_LATENCY)));
        vm.setEnv("PERP_SALT", vm.toString(SCRIPT_PERP_SALT));
        vm.setEnv("WITHDRAWAL_CAPACITY", vm.toString(uint256(SCRIPT_WITHDRAWAL_CAPACITY)));
        vm.setEnv("WITHDRAWAL_REFILL_PER_SECOND", vm.toString(uint256(SCRIPT_REFILL_PER_SECOND)));
        vm.setEnv("CHALLENGE_WINDOW", vm.toString(uint256(SCRIPT_CHALLENGE_WINDOW)));

        (address proxy, address implementation) = (new DeployPerpProxy()).run();
        Perp proxyPerp = Perp(proxy);

        assertEq(implementation, perpFactory.perpImplementation());
        assertEq(implementationOf(proxy), implementation);
        assertEq(proxyPerp.owner(), users.perpOwner);
        assertEq(proxyPerp.governor(), address(governor));
        assertEq(proxyPerp.emaWindow(), SCRIPT_EMA_WINDOW);
        assertEq(proxyPerp.latency(), SCRIPT_LATENCY);
        assertEq(proxyPerp.modules(), modules);
        WithdrawalController perpController = WithdrawalController(proxyPerp.withdrawalController());
        assertEq(perpController.perp(), proxy);
        assertEq(perpController.challengeWindow(), SCRIPT_CHALLENGE_WINDOW);
        ExitRateLimit memory expectedRateLimit = ExitRateLimit({
            capacity: SCRIPT_WITHDRAWAL_CAPACITY,
            available: SCRIPT_WITHDRAWAL_CAPACITY,
            refillPerSecond: SCRIPT_REFILL_PER_SECOND,
            lastUpdated: block.timestamp.toUint48()
        });
        assertRateLimit(perpController, expectedRateLimit);
        assertEq(PerpGuardHook(TEST_PERP_GUARD_HOOK).perps(proxyPerp.poolId()), proxy);
        (, uint160 sqrtPrice,,) = proxyPerp.poolState();
        assertGt(sqrtPrice, 0);
    }

    function test_upgradePerpProxy_UpgradesEveryOwnedPerp() public {
        Perp second = _createOriginPerp(SECOND_PERP_SALT);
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

    // Helpers

    /// @dev Creates a market that the scripts' broadcaster, the test transaction's origin, creates and owns.
    function _createOriginPerp(bytes32 salt) internal returns (Perp) {
        vm.prank(tx.origin);
        return Perp(
            perpFactory.createPerp(
                tx.origin, address(governor), modules, EMA_WINDOW, LATENCY, salt, openWithdrawalConfig()
            )
        );
    }
}
