// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {AccountingToken} from "../../../src/AccountingToken.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Perp} from "../../../src/Perp.sol";
import {PerpV2, WrongUUIDImplementation} from "../../mocks/PerpV2.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";
import {LibClone} from "@solady/src/utils/LibClone.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {PerpGuardHook} from "../../../src/PerpGuardHook.sol";
import "../../../src/libraries/Errors.sol";
import "../../../src/libraries/Constants.sol";
import "../../../src/libraries/Structs.sol";

contract PerpUUPSTest is Base {
    using SafeTransferLib for address;

    Perp internal perp;
    PoolKey internal marketPoolKey;
    Perp internal implementation;
    PerpV2 internal nextImplementation;
    uint256 internal constant UPGRADE_DELAY = 1 days;

    event Upgraded(address indexed implementation);

    function setUp() public override {
        super.setUp();
        implementation = Perp(PERP_FACTORY.PERP_IMPLEMENTATION());
        perp = Perp(
            PERP_FACTORY.createPerp(PERP_OWNER, PERP_NAME, PERP_SYMBOL, PERP_TOKEN_URI, modules, EMA_WINDOW, PERP_SALT)
        );
        marketPoolKey = perp.poolKey();
        nextImplementation = new PerpV2();
        vm.startPrank(PERP_OWNER);
        perp.submit(abi.encodeCall(Perp.setTimelock, (UPGRADE_DELAY)));
        perp.setTimelock(UPGRADE_DELAY);
        vm.stopPrank();
    }

    function test_InitializeImplementationReverts() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        _initialize(implementation);
    }

    function test_ReinitializeProxyReverts() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        _initialize(perp);
        assertEq(perp.owner(), PERP_OWNER);
    }

    function test_InitializeRequiresActiveERC1967Proxy() public {
        Perp clone = Perp(LibClone.clone(address(implementation)));
        vm.expectRevert(UUPSUpgradeable.UUPSUnauthorizedCallContext.selector);
        _initialize(clone);
    }

    function test_InitializeUninitializedProxy() public {
        Perp proxy = Perp(address(new ERC1967Proxy(address(implementation), "")));
        _initialize(proxy);
        assertEq(proxy.owner(), PERP_OWNER);
        assertEq(proxy.name(), PERP_NAME);
        assertEq(proxy.EMA_WINDOW(), EMA_WINDOW);
        assertEq(proxy.nextPosId(), 1);
        assertEq(proxy.rates().lastTouch, block.timestamp);
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        _initialize(proxy);
    }

    function test_UpgradeImplementationReverts() public {
        vm.expectRevert(UUPSUpgradeable.UUPSUnauthorizedCallContext.selector);
        implementation.upgradeToAndCall(address(nextImplementation), "");
    }

    function test_ProxiableUUIDRequiresImplementationContext() public {
        assertEq(implementation.proxiableUUID(), ERC1967Utils.IMPLEMENTATION_SLOT);
        vm.expectRevert(UUPSUpgradeable.UUPSUnauthorizedCallContext.selector);
        perp.proxiableUUID();
    }

    function test_UpgradeRequiresSubmittedCalldata() public {
        vm.prank(PERP_OWNER);
        vm.expectRevert(DataNotTimelocked.selector);
        perp.upgradeToAndCall(address(nextImplementation), "");
        assertEq(_implementation(perp), address(implementation));
    }

    function test_UpgradeRequiresExpiredTimelock() public {
        bytes memory operation = _schedule(address(nextImplementation), "");
        vm.expectRevert(TimelockNotExpired.selector);
        perp.upgradeToAndCall(address(nextImplementation), "");
        assertEq(perp.executableAt(operation), block.timestamp + UPGRADE_DELAY);
    }

    function test_UpgradeBindsImplementationAndMigrationCalldata() public {
        _schedule(address(nextImplementation), "");
        skip(UPGRADE_DELAY);
        vm.expectRevert(DataNotTimelocked.selector);
        perp.upgradeToAndCall(address(implementation), "");
        vm.expectRevert(DataNotTimelocked.selector);
        perp.upgradeToAndCall(address(nextImplementation), abi.encodeCall(PerpV2.initializeV2, (42)));
    }

    function test_RevokedUpgradeCannotExecute() public {
        bytes memory operation = _schedule(address(nextImplementation), "");
        vm.prank(PERP_OWNER);
        perp.revoke(operation);
        skip(UPGRADE_DELAY);
        vm.expectRevert(DataNotTimelocked.selector);
        perp.upgradeToAndCall(address(nextImplementation), "");
    }

    function test_AbdicatedUpgradeCannotExecute() public {
        bytes memory operation = _schedule(address(nextImplementation), "");
        vm.prank(PERP_OWNER);
        perp.submit(abi.encodeCall(Perp.abdicate, (UUPSUpgradeable.upgradeToAndCall.selector)));
        skip(UPGRADE_DELAY);
        perp.abdicate(UUPSUpgradeable.upgradeToAndCall.selector);
        vm.expectRevert(Abdicated.selector);
        perp.upgradeToAndCall(address(nextImplementation), "");
        assertGt(perp.executableAt(operation), 0);
        assertEq(_implementation(perp), address(implementation));
    }

    function test_UpgradeRejectsNonUUPSImplementation() public {
        address incompatible = address(new AccountingToken());
        _schedule(incompatible, "");
        skip(UPGRADE_DELAY);
        vm.expectRevert(abi.encodeWithSelector(ERC1967Utils.ERC1967InvalidImplementation.selector, incompatible));
        perp.upgradeToAndCall(incompatible, "");
        assertEq(_implementation(perp), address(implementation));
    }

    function test_UpgradeRejectsWrongUUID() public {
        address incompatible = address(new WrongUUIDImplementation());
        _schedule(incompatible, "");
        skip(UPGRADE_DELAY);
        vm.expectRevert(
            abi.encodeWithSelector(UUPSUpgradeable.UUPSUnsupportedProxiableUUID.selector, bytes32(uint256(1)))
        );
        perp.upgradeToAndCall(incompatible, "");
    }

    function test_UpgradeRejectsProxyAsImplementation() public {
        _schedule(address(perp), "");
        skip(UPGRADE_DELAY);
        vm.expectRevert(abi.encodeWithSelector(ERC1967Utils.ERC1967InvalidImplementation.selector, address(perp)));
        perp.upgradeToAndCall(address(perp), "");
    }

    function test_MatureUpgradeCanBeExecutedByAnyoneAndCannotReplay() public {
        bytes memory operation = _schedule(address(nextImplementation), "");
        skip(UPGRADE_DELAY);
        vm.expectEmit(true, false, false, true, address(perp));
        emit Upgraded(address(nextImplementation));
        perp.upgradeToAndCall(address(nextImplementation), "");
        assertEq(_implementation(perp), address(nextImplementation));
        assertEq(perp.executableAt(operation), 0);
        vm.expectRevert(DataNotTimelocked.selector);
        perp.upgradeToAndCall(address(nextImplementation), "");
    }

    function test_FailedMigrationRollsBackUpgradeAndTimelockConsumption() public {
        bytes memory migration = abi.encodeCall(Perp.setName, ("upgraded"));
        bytes memory operation = _schedule(address(nextImplementation), migration);
        skip(UPGRADE_DELAY);
        vm.expectRevert(Ownable.Unauthorized.selector);
        perp.upgradeToAndCall(address(nextImplementation), migration);
        assertEq(_implementation(perp), address(implementation));
        assertGt(perp.executableAt(operation), 0);
        assertEq(perp.name(), PERP_NAME);
        vm.prank(PERP_OWNER);
        perp.upgradeToAndCall(address(nextImplementation), migration);
        assertEq(perp.name(), "upgraded");
    }

    function test_UpgradePreservesLiveMarketAndTrading() public {
        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(perp), MAKER_1_MARGIN);
        uint256 makerId = perp.openMaker(maker1Params);
        vm.stopPrank();
        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        uint256 takerId = perp.openTaker(taker1Params);
        vm.stopPrank();

        bytes memory migration = abi.encodeCall(PerpV2.initializeV2, (42));
        _schedule(address(nextImplementation), migration);
        bytes memory pending = abi.encodeCall(Perp.setName, ("pending"));
        vm.startPrank(PERP_OWNER);
        perp.submit(pending);
        perp.submit(abi.encodeCall(Perp.abdicate, (Perp.setSymbol.selector)));
        vm.stopPrank();
        skip(UPGRADE_DELAY);
        perp.abdicate(Perp.setSymbol.selector);
        bytes32 beforeState = _marketState(makerId, takerId);
        uint256 balance = USDC.balanceOf(address(perp));
        uint256 readyAt = perp.executableAt(pending);
        vm.prank(PERP_OWNER);
        perp.upgradeToAndCall(address(nextImplementation), migration);

        assertEq(_marketState(makerId, takerId), beforeState, "market state changed during upgrade");
        assertEq(USDC.balanceOf(address(perp)), balance);
        assertEq(PerpV2(address(perp)).migrationValue(), 42);
        assertEq(perp.ownerOf(makerId), MAKER_1_HOLDER);
        assertEq(perp.ownerOf(takerId), TAKER_1_HOLDER);
        assertEq(perp.executableAt(pending), readyAt);
        assertTrue(perp.abdicated(Perp.setSymbol.selector));
        assertEq(PerpGuardHook(TEST_PERP_GUARD_HOOK).perps(perp.POOL_ID()), address(perp));
        vm.prank(PERP_OWNER);
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        PerpV2(address(perp)).initializeV2(43);

        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(
            AdjustTakerParams({posId: takerId, marginDelta: 0, perpDelta: -TAKER_1_PERP_DELTA, amt1Limit: 0})
        );
        assertGt(USDC.balanceOf(TAKER_1_HOLDER), 0, "upgraded market cannot pay out");
        assertEq(perp.openInterest().long, 0);
        assertGt(perp.makerDetails(makerId).liquidity, 0);
    }

    function test_MarketsSharingImplementationHaveIndependentStateAndUpgrades() public {
        Perp second =
            Perp(PERP_FACTORY.createPerp(MAKER_1_HOLDER, "Second", "TWO", "two", modules, 300, bytes32("two")));
        _schedule(address(nextImplementation), "");
        skip(UPGRADE_DELAY);
        perp.upgradeToAndCall(address(nextImplementation), "");
        assertEq(_implementation(second), address(implementation));
        assertEq(second.owner(), MAKER_1_HOLDER);
        assertEq(second.name(), "Second");
        assertEq(second.EMA_WINDOW(), 300);
        assertEq(perp.EMA_WINDOW(), EMA_WINDOW);
        assertNotEq(PoolId.unwrap(perp.POOL_ID()), PoolId.unwrap(second.POOL_ID()));
    }

    function _initialize(Perp target) internal {
        target.initialize(
            PROTOCOL_FEE_MANAGER,
            PROTOCOL_FEE,
            PERP_OWNER,
            PERP_NAME,
            PERP_SYMBOL,
            PERP_TOKEN_URI,
            modules,
            marketPoolKey,
            EMA_WINDOW,
            uint128(INITIAL_INDEX)
        );
    }

    function _schedule(address target, bytes memory migration) internal returns (bytes memory operation) {
        operation = _upgradeData(target, migration);
        vm.prank(PERP_OWNER);
        perp.submit(operation);
    }

    function _upgradeData(address target, bytes memory migration) internal pure returns (bytes memory) {
        return abi.encodeCall(UUPSUpgradeable.upgradeToAndCall, (target, migration));
    }

    function _implementation(Perp proxy) internal view returns (address) {
        return address(uint160(uint256(vm.load(address(proxy), ERC1967Utils.IMPLEMENTATION_SLOT))));
    }

    function _modulesState() internal view returns (bytes memory data) {
        bool success;
        (success, data) = address(perp).staticcall(abi.encodeWithSignature("modules()"));
        require(success);
    }

    function _marketState(uint256 makerId, uint256 takerId) internal view returns (bytes32) {
        return keccak256(
            bytes.concat(
                abi.encode(
                    perp.positions(makerId),
                    perp.makerDetails(makerId),
                    perp.positions(takerId),
                    perp.takerDetails(takerId)
                ),
                abi.encode(
                    perp.feeFund(),
                    perp.solvencyState(),
                    perp.openInterest(),
                    perp.capacity(),
                    perp.rates(),
                    perp.cumulatives()
                ),
                abi.encode(
                    perp.owner(),
                    perp.name(),
                    perp.symbol(),
                    perp.tokenURI(0),
                    _modulesState(),
                    perp.nextPosId(),
                    perp.protocolFee(),
                    perp.timelock()
                ),
                abi.encode(
                    perp.PROTOCOL_FEE_MANAGER(),
                    perp.EMA_WINDOW(),
                    perp.POOL_ID(),
                    perp.CURRENCY_0(),
                    perp.CURRENCY_1(),
                    perp.HOOKS()
                )
            )
        );
    }
}
