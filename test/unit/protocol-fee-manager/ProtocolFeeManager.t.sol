// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { Ownable } from "solady/src/auth/Ownable.sol";
import { IProtocolFeeManager } from "src/interfaces/IProtocolFeeManager.sol";
import { MAX_PROTOCOL_FEE } from "src/libraries/Constants.sol";
import { ProtocolFeeManager } from "src/ProtocolFeeManager.sol";

import { Defaults } from "../../utils/Defaults.sol";

contract ProtocolFeeManagerTest is Defaults {
    uint256 internal constant VALID_NEW_PROTOCOL_FEE = MAX_PROTOCOL_FEE - 1;

    ProtocolFeeManager internal protocolFeeManager;

    function setUp() public {
        createUsers();
        protocolFeeManager = new ProtocolFeeManager(users.owner);
    }

    // Reverts

    function test_setProtocolFee_Reverts_Unauthorized() public {
        vm.expectRevert(Ownable.Unauthorized.selector);
        vm.prank(users.attacker);
        protocolFeeManager.setProtocolFee(VALID_NEW_PROTOCOL_FEE);
    }

    function test_setProtocolFee_Reverts_ProtocolFeeTooHigh() public {
        vm.prank(users.owner);
        vm.expectRevert(IProtocolFeeManager.ProtocolFeeTooHigh.selector);
        protocolFeeManager.setProtocolFee(uint256(MAX_PROTOCOL_FEE) + 1);
    }

    // Happy paths

    function test_setProtocolFee_UpdatesFee() public {
        vm.expectEmit(address(protocolFeeManager));
        emit IProtocolFeeManager.ProtocolFeeSet(VALID_NEW_PROTOCOL_FEE);
        vm.prank(users.owner);
        protocolFeeManager.setProtocolFee(VALID_NEW_PROTOCOL_FEE);
        assertEq(protocolFeeManager.protocolFee(), VALID_NEW_PROTOCOL_FEE);
    }

    function test_setProtocolFee_AcceptsOnePercentCap() public {
        vm.expectEmit(address(protocolFeeManager));
        emit IProtocolFeeManager.ProtocolFeeSet(MAX_PROTOCOL_FEE);
        vm.prank(users.owner);
        protocolFeeManager.setProtocolFee(MAX_PROTOCOL_FEE);
        assertEq(protocolFeeManager.protocolFee(), MAX_PROTOCOL_FEE);
    }

    function test_canCollectProtocolFees_OnlyOwner() public view {
        assertTrue(protocolFeeManager.canCollectProtocolFees(users.owner));
        assertFalse(protocolFeeManager.canCollectProtocolFees(users.attacker));
    }

    function test_ownerTransition_MovesConfigurationAndCollectionAuthorityTogether() public {
        vm.prank(users.owner);
        protocolFeeManager.setProtocolFee(VALID_NEW_PROTOCOL_FEE);
        vm.prank(users.owner);
        protocolFeeManager.transferOwnership(users.perpOwner);
        assertEq(protocolFeeManager.protocolFee(), VALID_NEW_PROTOCOL_FEE, "ownership changed configured fee");
        assertFalse(protocolFeeManager.canCollectProtocolFees(users.owner), "former owner retains collection authority");
        assertTrue(protocolFeeManager.canCollectProtocolFees(users.perpOwner), "current owner cannot collect");
        vm.expectRevert(Ownable.Unauthorized.selector);
        vm.prank(users.owner);
        protocolFeeManager.setProtocolFee(0);
        assertEq(protocolFeeManager.protocolFee(), VALID_NEW_PROTOCOL_FEE, "rejected update changed fee");
        vm.expectRevert(IProtocolFeeManager.ProtocolFeeTooHigh.selector);
        vm.prank(users.perpOwner);
        protocolFeeManager.setProtocolFee(MAX_PROTOCOL_FEE + 1);
        assertEq(protocolFeeManager.protocolFee(), VALID_NEW_PROTOCOL_FEE, "invalid current-owner update changed fee");
        vm.prank(users.perpOwner);
        protocolFeeManager.setProtocolFee(0);
        assertEq(protocolFeeManager.protocolFee(), 0);
    }
}
