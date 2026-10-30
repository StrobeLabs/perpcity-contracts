// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { IERC1967 } from "@openzeppelin/contracts/interfaces/IERC1967.sol";
import { Initializable } from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import { PoolId } from "@uniswap/v4-core/src/types/PoolId.sol";
import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { LibClone } from "solady/src/utils/LibClone.sol";
import { SafeTransferLib } from "solady/src/utils/SafeTransferLib.sol";
import { IPerp } from "src/interfaces/IPerp.sol";
import { USDC } from "src/libraries/Constants.sol";
import { Errors } from "src/libraries/Errors.sol";
import { PerpGuardHook } from "src/PerpGuardHook.sol";

import { Base } from "../../Base.sol";
import { IPerpV2 } from "../../mocks/IPerpV2.sol";

contract UpgradeTest is Base {
    using SafeTransferLib for address;

    /// @dev The value `PerpV2.initializeV2` migrates into storage.
    uint256 internal constant MIGRATION_VALUE = 42;

    IPerp internal implementation;
    IPerpV2 internal nextImplementation;
    // Cached so _initialize makes no external call before the one an expectRevert guards.
    PoolKey internal perpPoolKey;

    function setUp() public override {
        super.setUp();
        implementation = IPerp(perpFactory.perpImplementation());
        perpPoolKey = perp.poolKey();
        nextImplementation = IPerpV2(deployCode("PerpV2.sol"));
        vm.label(address(nextImplementation), "nextImplementation");
    }

    // Reverts

    function test_initialize_Reverts_AlreadyInitialized() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        _initialize(perp);
    }

    function test_initialize_Reverts_NotAnERC1967Proxy() public {
        IPerp clone = IPerp(LibClone.clone(address(implementation)));
        vm.label(address(clone), "clone");
        vm.expectRevert(UUPSUpgradeable.UUPSUnauthorizedCallContext.selector);
        _initialize(clone);
    }

    function test_initialize_Reverts_OnImplementation() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        _initialize(implementation);
    }

    function test_upgradeToAndCall_Reverts_NotOwner() public {
        expectRevert_NotOwner(abi.encodeCall(UUPSUpgradeable.upgradeToAndCall, (address(nextImplementation), "")));
    }

    function test_upgradeToAndCall_Reverts_Abdicated() public {
        vm.startPrank(address(governor));
        perp.abdicate(IPerp.setWithdrawalController.selector);
        perp.abdicate(IPerp.setTvlCap.selector);
        perp.abdicate(UUPSUpgradeable.upgradeToAndCall.selector);
        perp.setGovernor(users.owner);
        vm.stopPrank();

        vm.startPrank(users.perpOwner);
        perp.setEmaWindow(EMA_WINDOW + 1);
        perp.transferOwnership(users.positionRecipient);
        vm.stopPrank();
        vm.prank(users.positionRecipient);
        perp.setLatency(LATENCY + 1);
        vm.prank(users.owner);
        perp.setFeesModule(fees);
        assertEq(perp.governor(), users.owner);
        assertEq(perp.owner(), users.positionRecipient);
        assertTrue(perp.abdicated(UUPSUpgradeable.upgradeToAndCall.selector));
        assertTrue(perp.abdicated(IPerp.setWithdrawalController.selector));
        assertTrue(perp.abdicated(IPerp.setTvlCap.selector));

        vm.prank(users.positionRecipient);
        vm.expectRevert(Errors.Abdicated.selector);
        perp.upgradeToAndCall(address(nextImplementation), "");
        vm.prank(users.positionRecipient);
        vm.expectRevert(Errors.Abdicated.selector);
        perp.upgradeToAndCall(address(implementation), "");
        vm.prank(users.owner);
        vm.expectRevert(Errors.Abdicated.selector);
        perp.setWithdrawalController(address(0));
        vm.prank(users.owner);
        vm.expectRevert(Errors.Abdicated.selector);
        perp.setTvlCap(1);
        assertEq(implementationOf(address(perp)), address(implementation), "frozen implementation changed");
        assertEq(perp.withdrawalController(), address(controller));
    }

    // Happy paths

    function test_upgradeToAndCall_OwnerUpgradesImmediately() public {
        vm.expectEmit(address(perp));
        emit IERC1967.Upgraded(address(nextImplementation));
        vm.prank(users.perpOwner);
        perp.upgradeToAndCall(address(nextImplementation), abi.encodeCall(IPerpV2.initializeV2, (MIGRATION_VALUE)));

        assertEq(implementationOf(address(perp)), address(nextImplementation));
        assertEq(IPerpV2(address(perp)).migrationValue(), MIGRATION_VALUE);
    }

    function test_upgradeToAndCall_PreservesPerpStateAndTrading() public {
        openMaker1();
        openTaker1();

        vm.prank(address(governor));
        perp.abdicate(IPerp.setWithdrawalController.selector);

        bytes32 stateBefore = _perpState(posIds.maker1, posIds.taker1);
        uint256 usdcBefore = USDC.balanceOf(address(perp));

        vm.prank(users.perpOwner);
        perp.upgradeToAndCall(address(nextImplementation), abi.encodeCall(IPerpV2.initializeV2, (MIGRATION_VALUE)));

        assertEq(implementationOf(address(perp)), address(nextImplementation));
        assertEq(_perpState(posIds.maker1, posIds.taker1), stateBefore, "market state changed during upgrade");
        assertEq(USDC.balanceOf(address(perp)), usdcBefore);
        assertEq(IPerpV2(address(perp)).migrationValue(), MIGRATION_VALUE);
        assertTrue(perp.abdicated(IPerp.setWithdrawalController.selector));
        assertEq(controller.perp(), address(perp));
        assertEq(PerpGuardHook(TEST_PERP_GUARD_HOOK).perps(perp.poolId()), address(perp));

        // Trading continues on the upgraded market: the taker closes and is paid through the controller.
        uint256 holderBefore = USDC.balanceOf(users.taker1);
        vm.prank(users.taker1);
        perp.adjustTaker(adjustTakerParams(posIds.taker1, 0, -TAKER_1_PERP_DELTA));
        assertGt(USDC.balanceOf(users.taker1), holderBefore, "upgraded market cannot pay out");
        assertEq(perp.positionOwner(posIds.taker1), address(0));
        assertEq(perp.openInterest().long, 0);
        assertGt(perp.makerDetails(posIds.maker1).liquidity, 0);
    }

    function test_upgradeToAndCall_PerpsShareImplementationButUpgradeIndependently() public {
        uint24 secondEmaWindow = 5 minutes;
        IPerp second = IPerp(
            perpFactory.createPerp(
                users.perpOwner,
                address(governor),
                modules,
                secondEmaWindow,
                LATENCY,
                bytes32("second"),
                openWithdrawalConfig()
            )
        );
        vm.label(address(second), "second");
        assertEq(implementationOf(address(second)), address(implementation));

        vm.prank(users.perpOwner);
        perp.upgradeToAndCall(address(nextImplementation), "");

        assertEq(implementationOf(address(perp)), address(nextImplementation));
        assertEq(implementationOf(address(second)), address(implementation));
        assertEq(second.owner(), users.perpOwner);
        assertEq(second.emaWindow(), secondEmaWindow);
        assertEq(perp.emaWindow(), EMA_WINDOW);
        assertNotEq(PoolId.unwrap(perp.poolId()), PoolId.unwrap(second.poolId()));
    }

    // Helpers

    function _initialize(IPerp target) internal {
        target.initialize(
            protocolFeeManager,
            PROTOCOL_FEE,
            users.perpOwner,
            address(governor),
            address(controller),
            modules,
            perpPoolKey,
            EMA_WINDOW,
            LATENCY,
            uint128(INITIAL_INDEX)
        );
    }

    /// @dev Hash of the exposed market state the upgrade must leave untouched.
    function _perpState(uint256 makerId, uint256 takerId) internal view returns (bytes32) {
        return keccak256(
            bytes.concat(
                abi.encode(
                    perp.positions(makerId),
                    perp.makerDetails(makerId),
                    perp.positions(takerId),
                    perp.takerDetails(takerId),
                    perp.positionOwner(makerId),
                    perp.positionOwner(takerId)
                ),
                abi.encode(
                    perp.feeFund(),
                    perp.solvencyState(),
                    perp.openInterest(),
                    perp.capacity(),
                    perp.rates(),
                    perp.cumulatives(),
                    perp.fundingState(),
                    perp.utilizationBand()
                ),
                abi.encode(
                    perp.owner(),
                    perp.governor(),
                    perp.modules(),
                    perp.nextPosId(),
                    perp.protocolFee(),
                    perp.tvlCap(),
                    perp.emaWindow(),
                    perp.latency(),
                    perp.withdrawalController(),
                    perp.permissionlessDonationsEnabled()
                ),
                abi.encode(perp.protocolFeeManager(), perp.poolId(), perp.currency0(), perp.currency1(), perp.hooks())
            )
        );
    }
}
