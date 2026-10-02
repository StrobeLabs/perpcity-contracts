// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import "../../../src/libraries/Structs.sol";
import {Base} from "../../UnitBase.sol";
import {Perp} from "../../../src/Perp.sol";
import {PerpV2} from "../../mocks/PerpV2.sol";
import {Deploy} from "../../../script/Deploy.s.sol";
import {PerpFactory} from "../../../src/PerpFactory.sol";
import {DeployPerpProxy} from "../../../script/DeployPerpProxy.s.sol";
import {UpgradePerpProxy} from "../../../script/UpgradePerpProxy.s.sol";
import {UpgradeDeterministicPerpProxy} from "../../../script/UpgradeDeterministicPerpProxy.s.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {PerpGuardHook} from "../../../src/PerpGuardHook.sol";
import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";

contract PerpProxyScriptsTest is Base {
    Perp internal perp;
    PerpV2 internal nextImplementation;

    function setUp() public override {
        super.setUp();
        // startBroadcast() uses the sender of the test transaction.
        perp = Perp(
            PERP_FACTORY.createPerp(tx.origin, PERP_NAME, PERP_SYMBOL, PERP_TOKEN_URI, modules, EMA_WINDOW, PERP_SALT)
        );
        nextImplementation = new PerpV2();
    }

    function test_ProtocolDeploymentBindsFactoryHookAndUUPSImplementation() public {
        vm.setEnv("OWNER", vm.toString(PERP_OWNER));
        vm.setEnv("MAX_PROTOCOL_FEE", vm.toString(MAX_PROTOCOL_FEE));
        (PerpFactory factory, PerpGuardHook hook, Perp initialImplementation) = (new Deploy()).run();
        assertEq(factory.PERP_IMPLEMENTATION(), address(initialImplementation));
        assertEq(factory.PERP_GUARD_HOOK(), address(hook));
        assertEq(hook.PERP_FACTORY(), address(factory));
        assertEq(initialImplementation.proxiableUUID(), ERC1967Utils.IMPLEMENTATION_SLOT);
        Perp market = Perp(
            factory.createPerp(PERP_OWNER, PERP_NAME, PERP_SYMBOL, PERP_TOKEN_URI, modules, EMA_WINDOW, PERP_SALT)
        );
        assertTrue(factory.perps(address(market)));
        assertEq(_implementation(address(market)), address(initialImplementation));
        assertEq(hook.perps(market.POOL_ID()), address(market));
    }

    function test_DeployScriptInitializesAndRegistersCompleteMarket() public {
        vm.setEnv("PERP_FACTORY", vm.toString(address(PERP_FACTORY)));
        vm.setEnv("OWNER", vm.toString(PERP_OWNER));
        vm.setEnv("PERP_NAME", "Script Market");
        vm.setEnv("PERP_SYMBOL", "SCRIPT");
        vm.setEnv("PERP_TOKEN_URI", "script-uri");
        vm.setEnv("BEACON", vm.toString(address(modules.beacon)));
        vm.setEnv("FEES_MODULE", vm.toString(address(modules.fees)));
        vm.setEnv("FUNDING_MODULE", vm.toString(address(modules.funding)));
        vm.setEnv("MARGIN_RATIOS_MODULE", vm.toString(address(modules.marginRatios)));
        vm.setEnv("PRICE_IMPACT_MODULE", vm.toString(address(modules.priceImpact)));
        vm.setEnv("PRICING_MODULE", vm.toString(address(modules.pricing)));
        vm.setEnv("EMA_WINDOW", "300");
        vm.setEnv("PERP_SALT", vm.toString(bytes32("script-market")));
        (address proxy, address implementation) = (new DeployPerpProxy()).run();
        Perp market = Perp(proxy);
        assertTrue(PERP_FACTORY.perps(proxy));
        assertEq(_implementation(proxy), implementation);
        assertEq(implementation, PERP_FACTORY.PERP_IMPLEMENTATION());
        assertEq(market.owner(), PERP_OWNER);
        assertEq(market.name(), "Script Market");
        assertEq(market.symbol(), "SCRIPT");
        assertEq(market.tokenURI(0), "script-uri");
        assertEq(market.EMA_WINDOW(), 300);
        (
            IBeacon beacon,
            IFees fees,
            IFunding funding,
            IMarginRatios marginRatios,
            IPriceImpact priceImpact,
            IPricing pricing
        ) = market.modules();
        assertEq(address(beacon), address(modules.beacon));
        assertEq(address(fees), address(modules.fees));
        assertEq(address(funding), address(modules.funding));
        assertEq(address(marginRatios), address(modules.marginRatios));
        assertEq(address(priceImpact), address(modules.priceImpact));
        assertEq(address(pricing), address(modules.pricing));
        assertEq(PerpGuardHook(TEST_PERP_GUARD_HOOK).perps(market.POOL_ID()), proxy);
        (, uint160 sqrtPrice,,) = market.poolState();
        assertGt(sqrtPrice, 0);
    }

    function test_UpgradeScriptExecutesImmediatelyWithActiveAdminTimelock() public {
        vm.startPrank(tx.origin);
        perp.submit(abi.encodeCall(Perp.setTimelock, (1 days)));
        perp.setTimelock(1 days);
        vm.stopPrank();
        bytes memory data = abi.encodeCall(PerpV2.initializeV2, (99));
        (new UpgradePerpProxy()).run(address(perp), address(nextImplementation), data);
        assertEq(_implementation(address(perp)), address(nextImplementation));
        assertEq(PerpV2(address(perp)).migrationValue(), 99);
        assertEq(perp.timelock(), 1 days);
    }

    function test_DeterministicUpgradeWithoutMigrationCanBeRepeated() public {
        UpgradeDeterministicPerpProxy script = new UpgradeDeterministicPerpProxy();
        script.run(address(perp), address(nextImplementation), "");
        script.run(address(perp), address(nextImplementation), "");
        assertEq(_implementation(address(perp)), address(nextImplementation));
    }

    function test_DeterministicUpgradeExecutesMigrationOnCurrentImplementation() public {
        UpgradeDeterministicPerpProxy script = new UpgradeDeterministicPerpProxy();
        script.run(address(perp), address(nextImplementation), "");
        bytes memory data = abi.encodeCall(PerpV2.initializeV2, (123));
        script.run(address(perp), address(nextImplementation), data);
        assertEq(PerpV2(address(perp)).migrationValue(), 123);
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        script.run(address(perp), address(nextImplementation), data);
        vm.stopBroadcast();
        assertEq(PerpV2(address(perp)).migrationValue(), 123);
    }

    function _implementation(address proxy) internal view returns (address) {
        return address(uint160(uint256(vm.load(proxy, ERC1967Utils.IMPLEMENTATION_SLOT))));
    }
}
