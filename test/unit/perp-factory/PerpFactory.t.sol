// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IdentityBeacon} from "@strobe/beacons/src/core/identity/IdentityBeacon.sol";
import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";
import {LibClone} from "solady/src/utils/LibClone.sol";
import {IPerpGuardHook} from "src/interfaces/IPerpGuardHook.sol";
import {IPerpFactory} from "src/interfaces/IPerpFactory.sol";
import {IFees} from "src/interfaces/modules/IFees.sol";
import {Q96} from "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import {PerpFactory} from "src/PerpFactory.sol";

import {PerpFactoryTestBase} from "../../utils/PerpFactoryTestBase.sol";
import {ConfigurableBeacon, NoIndexBeacon} from "../../mocks/Beacon.sol";
import {PerpV2, WrongUUIDImplementation} from "../../mocks/PerpV2.sol";

contract PerpFactoryTest is PerpFactoryTestBase {
    uint256 internal constant INDEX_BELOW_MIN = Q96 / 1_000_001;

    uint256 internal constant INDEX_ABOVE_MAX = Q96 * 1_000_001;

    function test_createPerp_Reverts_EmaWindowTooLow() public {
        uint24 emaWindow = 0;
        vm.expectRevert(Errors.EmaWindowTooLow.selector);
        vm.prank(users.perpOwner);
        perpFactory.createPerp(
            users.perpOwner, address(governor), modules, emaWindow, LATENCY, PERP_SALT, openWithdrawalConfig()
        );
    }

    function test_createPerp_Reverts_UnavailableMaxSwapFee() public {
        bytes memory failure = abi.encodeWithSignature("ModuleUnavailable()");
        vm.mockCallRevert(address(modules.fees), abi.encodeCall(IFees.maxSwapFee, ()), failure);
        vm.expectRevert(failure);
        vm.prank(users.perpOwner);
        perpFactory.createPerp(
            users.perpOwner, address(governor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
        );
    }

    function test_createPerp_LateRegistrationFailureAllowsSameSaltRetry() public {
        address expectedPerp = vm.computeCreateAddress(address(perpFactory), vm.getNonce(address(perpFactory)) + 3);
        bytes memory failure = abi.encodeWithSignature("RegistrationFailed()");
        vm.mockCallRevert(TEST_PERP_GUARD_HOOK, abi.encodeWithSelector(IPerpGuardHook.registerPerp.selector), failure);
        vm.expectRevert(failure);
        vm.prank(users.perpOwner);
        perpFactory.createPerp(
            users.perpOwner, address(governor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
        );
        vm.clearMockedCalls();
        assertEq(address(_createWithSalt(users.perpOwner)), expectedPerp, "failed creation consumes no salt or nonce");
    }

    function test_createPerp_Reverts_StartingPriceTooLow() public {
        modules.beacon = new IdentityBeacon(ecdsaVerifier, INDEX_BELOW_MIN);

        vm.expectRevert(Errors.PriceOutsideRange.selector);
        vm.prank(users.perpOwner);
        perpFactory.createPerp(
            users.perpOwner, address(governor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
        );
    }

    function test_createPerp_Reverts_StartingPriceTooHigh() public {
        modules.beacon = new IdentityBeacon(ecdsaVerifier, INDEX_ABOVE_MAX);

        vm.expectRevert(Errors.PriceOutsideRange.selector);
        vm.prank(users.perpOwner);
        perpFactory.createPerp(
            users.perpOwner, address(governor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
        );
    }

    function test_createPerp_Reverts_BeaconMissingIndexAbi() public {
        modules.beacon = IBeacon(address(new NoIndexBeacon()));
        vm.expectRevert(Errors.BeaconIndexUnreadable.selector);
        vm.prank(users.perpOwner);
        perpFactory.createPerp(
            users.perpOwner, address(governor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
        );
    }

    function test_createPerp_Reverts_StaleBeacon() public {
        vm.warp(LATENCY + 1 days);
        modules.beacon = new ConfigurableBeacon(INITIAL_INDEX, block.timestamp - LATENCY - 1);
        vm.expectRevert(Errors.StaleBeaconIndex.selector);
        vm.prank(users.perpOwner);
        perpFactory.createPerp(
            users.perpOwner, address(governor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
        );
    }

    function test_createPerp_Reverts_FutureBeaconTimestamp() public {
        modules.beacon = new ConfigurableBeacon(INITIAL_INDEX, block.timestamp + 1);
        vm.expectRevert(Errors.StaleBeaconIndex.selector);
        vm.prank(users.perpOwner);
        perpFactory.createPerp(
            users.perpOwner, address(governor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
        );
    }

    function test_createPerp_Reverts_ZeroGovernor() public {
        vm.expectRevert(Errors.ZeroAddress.selector);
        vm.prank(users.perpOwner);
        perpFactory.createPerp(
            users.perpOwner, address(0), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
        );
    }

    /// @dev The salt namespace is the caller's, so reusing it fails even for a different market owner.
    function test_createPerp_Reverts_DuplicateCallerAndSalt() public {
        _createWithSalt(users.perpOwner);
        vm.expectRevert(LibClone.DeploymentFailed.selector);
        vm.prank(users.perpOwner);
        perpFactory.createPerp(
            users.attacker, address(governor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
        );
    }

    function test_unlockCallback_Reverts_NotPoolManager() public {
        vm.expectRevert(IPerpFactory.NotPoolManager.selector);
        vm.prank(users.attacker);
        perpFactory.unlockCallback("");
    }

    function test_constructor_Reverts_NotAContract() public {
        address eoa = users.owner;
        address controllerImpl = address(withdrawalControllerImpl);
        address perpImpl = perpFactory.perpImplementation();

        vm.expectRevert(IPerpFactory.NotAContract.selector);
        new PerpFactory(address(accountingTokenImpl), protocolFeeManager, TEST_PERP_GUARD_HOOK, eoa, perpImpl);

        vm.expectRevert(IPerpFactory.NotAContract.selector);
        new PerpFactory(eoa, protocolFeeManager, TEST_PERP_GUARD_HOOK, controllerImpl, perpImpl);

        vm.expectRevert(IPerpFactory.NotAContract.selector);
        new PerpFactory(address(accountingTokenImpl), protocolFeeManager, TEST_PERP_GUARD_HOOK, controllerImpl, eoa);
    }

    function test_constructor_Reverts_InvalidPerpImplementation() public {
        address controllerImpl = address(withdrawalControllerImpl);
        vm.expectRevert(IPerpFactory.InvalidPerpImplementation.selector);
        new PerpFactory(
            address(accountingTokenImpl), protocolFeeManager, TEST_PERP_GUARD_HOOK, controllerImpl, controllerImpl
        );
    }

    function test_setPerpImplementation_Reverts_NotProtocolOwner() public {
        address next = address(new PerpV2());

        vm.prank(users.perpOwner);
        vm.expectRevert(IPerpFactory.NotProtocolOwner.selector);
        perpFactory.setPerpImplementation(next);

        // The authority follows ProtocolFeeManager ownership.
        vm.prank(users.owner);
        protocolFeeManager.transferOwnership(users.perpOwner);
        vm.prank(users.owner);
        vm.expectRevert(IPerpFactory.NotProtocolOwner.selector);
        perpFactory.setPerpImplementation(next);

        vm.prank(users.perpOwner);
        perpFactory.setPerpImplementation(next);
    }

    function test_setPerpImplementation_Reverts_InvalidImplementation() public {
        address wrongUUID = address(new WrongUUIDImplementation());

        vm.startPrank(users.owner);
        vm.expectRevert(IPerpFactory.NotAContract.selector);
        perpFactory.setPerpImplementation(address(0));
        vm.expectRevert(IPerpFactory.NotAContract.selector);
        perpFactory.setPerpImplementation(users.perpOwner);
        vm.expectRevert(IPerpFactory.InvalidPerpImplementation.selector);
        perpFactory.setPerpImplementation(address(accountingTokenImpl));
        vm.expectRevert(IPerpFactory.InvalidPerpImplementation.selector);
        perpFactory.setPerpImplementation(wrongUUID);
        vm.expectRevert(IPerpFactory.InvalidPerpImplementation.selector);
        perpFactory.setPerpImplementation(address(perp));
        vm.stopPrank();
    }
}
