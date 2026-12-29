// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { TimelockController } from "@openzeppelin/contracts/governance/TimelockController.sol";
import { ERC1967Utils } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import { Test } from "forge-std/Test.sol";
import { Ownable } from "solady/src/auth/Ownable.sol";
import { AccountingToken } from "src/AccountingToken.sol";
import { IPerp } from "src/interfaces/IPerp.sol";
import { E6, POOL_MANAGER, Q96, WAD } from "src/libraries/Constants.sol";
import { Modules, WithdrawalConfig } from "src/libraries/Structs.sol";
import { Fees } from "src/modules/Fees.sol";
import { Funding } from "src/modules/Funding.sol";
import { MarginRatios } from "src/modules/MarginRatios.sol";
import { PriceImpact } from "src/modules/PriceImpact.sol";
import { Pricing } from "src/modules/Pricing.sol";
import { Perp } from "src/Perp.sol";
import { PerpFactory } from "src/PerpFactory.sol";
import { PerpGuardHook } from "src/PerpGuardHook.sol";
import { ProtocolFeeManager } from "src/ProtocolFeeManager.sol";
import { WithdrawalController } from "src/WithdrawalController.sol";
import { Deploy } from "./../../../script/Deploy.s.sol";
import { DeployPerpProxy } from "./../../../script/DeployPerpProxy.s.sol";
import { SetPerpImplementation } from "./../../../script/SetPerpImplementation.s.sol";
import { UpgradePerpProxy } from "./../../../script/UpgradePerpProxy.s.sol";
import { FixedBeacon } from "./../../mocks/Beacon.sol";
import { PerpV2 } from "./../../mocks/PerpV2.sol";
import { ARBITRUM_SEPOLIA_POOL_MANAGER_BYTECODE } from "./../../mocks/PoolManagerBytecode.sol";

/// @dev The scripts deploy production `Perp` and `PerpFactory` bytecode, so this suite compiles with via_ir. It deploys
/// its own production stack instead of inheriting `Base`, which the other suites compile without via_ir.
contract PerpProxyScriptsTest is Test {
    // address carrying the guard hook's permission flags, where the fixture factory expects its hook
    address internal constant PERP_GUARD_HOOK = address(0x2AA0);

    // market configuration shared by the fixture's markets
    bytes32 internal constant PERP_SALT = bytes32("salt");
    bytes32 internal constant SECOND_PERP_SALT = bytes32("second");
    uint24 internal constant EMA_WINDOW = 10 minutes;
    uint32 internal constant LATENCY = 24 hours;
    uint48 internal constant TIMELOCK_DELAY = 2 days;

    // market configuration DeployPerpProxy reads from the environment
    bytes32 internal constant SCRIPT_PERP_SALT = bytes32("script-market");
    uint24 internal constant SCRIPT_EMA_WINDOW = 5 minutes;
    uint32 internal constant SCRIPT_LATENCY = 1 hours;
    uint128 internal constant SCRIPT_WITHDRAWAL_CAPACITY = 20_000e6;
    uint128 internal constant SCRIPT_REFILL_PER_SECOND = 50e6;
    uint48 internal constant SCRIPT_CHALLENGE_WINDOW = 1 hours;

    address internal owner;
    address internal perpOwner;
    TimelockController internal governor;
    ProtocolFeeManager internal protocolFeeManager;
    PerpFactory internal perpFactory;
    Modules internal modules;
    IPerp internal perp;
    PerpV2 internal nextImplementation;

    function setUp() public {
        owner = makeAddr("owner");
        perpOwner = makeAddr("perpOwner");
        // Every script reads OWNER when constructed.
        vm.setEnv("OWNER", vm.toString(owner));
        vm.etch(address(POOL_MANAGER), ARBITRUM_SEPOLIA_POOL_MANAGER_BYTECODE);

        protocolFeeManager = new ProtocolFeeManager(owner);
        address[] memory proposers = new address[](1);
        proposers[0] = owner;
        governor = new TimelockController(TIMELOCK_DELAY, proposers, new address[](1), address(0));
        perpFactory = new PerpFactory(
            address(new AccountingToken()),
            protocolFeeManager,
            PERP_GUARD_HOOK,
            address(new WithdrawalController()),
            address(new Perp())
        );
        deployCodeTo("PerpGuardHook.sol", abi.encode(address(perpFactory)), PERP_GUARD_HOOK);

        // No script trades, so the modules only need parameters their constructors accept.
        modules = Modules({
            beacon: new FixedBeacon(50 * Q96),
            fees: new Fees(
                owner, 100, 1000, Fees.LpFeeConfig(10_000, 10_000, 1, 0, uint24(E6)), 0.8e18, 0.01e18, 0.01e18, 10_000
            ),
            funding: new Funding(owner, WAD, WAD),
            marginRatios: new MarginRatios(
                owner,
                TIMELOCK_DELAY,
                MarginRatios.Ratios(1e6, 0.9e6, 0.8e6),
                MarginRatios.Ratios(0.1e6, 0.05e6, 0.02e6)
            ),
            priceImpact: new PriceImpact(owner, 0.1e18),
            pricing: new Pricing(owner, 0.1e18)
        });

        // Scripts broadcast from the test transaction's origin, so markets they must own are created for it.
        perp = _createOriginPerp(PERP_SALT);
        nextImplementation = new PerpV2();
    }

    // Reverts

    function test_upgradePerpProxy_Reverts_NotOwner() public {
        vm.prank(perpOwner);
        address foreign = perpFactory.createPerp(
            perpOwner, address(governor), modules, EMA_WINDOW, LATENCY, PERP_SALT, _withdrawalConfig()
        );
        address[] memory proxies = new address[](1);
        proxies[0] = foreign;
        UpgradePerpProxy script = new UpgradePerpProxy();

        vm.expectRevert(Ownable.Unauthorized.selector);
        script.run(proxies, address(nextImplementation), "");
    }

    // Happy paths

    function test_deploy_BindsFactoryHookAndImplementation() public {
        (PerpFactory factory, PerpGuardHook hook, Perp implementation) = (new Deploy()).run();

        assertEq(factory.perpImplementation(), address(implementation));
        assertEq(factory.PERP_GUARD_HOOK(), address(hook));
        assertEq(hook.PERP_FACTORY(), address(factory));
        assertEq(implementation.proxiableUUID(), ERC1967Utils.IMPLEMENTATION_SLOT);

        vm.prank(perpOwner);
        Perp proxyPerp = Perp(
            factory.createPerp(
                perpOwner, address(governor), modules, EMA_WINDOW, LATENCY, PERP_SALT, _withdrawalConfig()
            )
        );
        assertEq(_implementationOf(address(proxyPerp)), address(implementation));
        assertEq(hook.perps(proxyPerp.poolId()), address(proxyPerp));
    }

    function test_deployPerpProxy_CreatesPerpFromEnvironment() public {
        vm.setEnv("PERP_FACTORY", vm.toString(address(perpFactory)));
        vm.setEnv("PERP_OWNER", vm.toString(perpOwner));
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
        assertEq(_implementationOf(proxy), implementation);
        assertEq(proxyPerp.owner(), perpOwner);
        assertEq(proxyPerp.governor(), address(governor));
        assertEq(proxyPerp.emaWindow(), SCRIPT_EMA_WINDOW);
        assertEq(proxyPerp.latency(), SCRIPT_LATENCY);
        assertEq(abi.encode(proxyPerp.modules()), abi.encode(modules));
        WithdrawalController perpController = WithdrawalController(proxyPerp.withdrawalController());
        assertEq(perpController.perp(), proxy);
        assertEq(perpController.challengeWindow(), SCRIPT_CHALLENGE_WINDOW);
        (uint128 capacity, uint128 available, uint128 refillPerSecond, uint48 lastUpdated) = perpController.rateLimit();
        assertEq(capacity, SCRIPT_WITHDRAWAL_CAPACITY);
        assertEq(available, SCRIPT_WITHDRAWAL_CAPACITY);
        assertEq(refillPerSecond, SCRIPT_REFILL_PER_SECOND);
        assertEq(lastUpdated, block.timestamp);
        assertEq(PerpGuardHook(PERP_GUARD_HOOK).perps(proxyPerp.poolId()), proxy);
        (, uint160 sqrtPrice,,) = proxyPerp.poolState();
        assertGt(sqrtPrice, 0);
    }

    function test_upgradePerpProxy_UpgradesEveryOwnedPerp() public {
        IPerp second = _createOriginPerp(SECOND_PERP_SALT);
        address[] memory proxies = new address[](2);
        proxies[0] = address(perp);
        proxies[1] = address(second);

        (new UpgradePerpProxy()).run(proxies, address(nextImplementation), abi.encodeCall(PerpV2.initializeV2, (99)));

        assertEq(_implementationOf(address(perp)), address(nextImplementation));
        assertEq(_implementationOf(address(second)), address(nextImplementation));
        assertEq(PerpV2(address(perp)).migrationValue(), 99);
        assertEq(PerpV2(address(second)).migrationValue(), 99);
        assertEq(perp.owner(), tx.origin);
    }

    function test_setPerpImplementation_RepointsFactory() public {
        address original = perpFactory.perpImplementation();
        vm.prank(owner);
        protocolFeeManager.transferOwnership(tx.origin);

        (new SetPerpImplementation()).run(address(perpFactory), address(nextImplementation));
        assertEq(perpFactory.perpImplementation(), address(nextImplementation));

        address deployed = (new SetPerpImplementation()).deployAndSet(address(perpFactory));
        assertEq(perpFactory.perpImplementation(), deployed);
        assertEq(Perp(deployed).proxiableUUID(), ERC1967Utils.IMPLEMENTATION_SLOT);
        // Repointing the factory only affects markets created from now on.
        assertEq(_implementationOf(address(perp)), original);
    }

    // Helpers

    /// @dev Creates a market that the scripts' broadcaster, the test transaction's origin, creates and owns.
    function _createOriginPerp(bytes32 salt) internal returns (IPerp) {
        vm.prank(tx.origin);
        return IPerp(
            perpFactory.createPerp(
                tx.origin, address(governor), modules, EMA_WINDOW, LATENCY, salt, _withdrawalConfig()
            )
        );
    }

    function _implementationOf(address proxy) internal view returns (address) {
        return address(uint160(uint256(vm.load(proxy, ERC1967Utils.IMPLEMENTATION_SLOT))));
    }

    /// @dev A controller that releases every withdrawal instantly.
    function _withdrawalConfig() internal pure returns (WithdrawalConfig memory) {
        return
            WithdrawalConfig({
                capacity: type(uint128).max,
                refillPerSecond: type(uint128).max,
                challengeWindow: 1 days
            });
    }
}
