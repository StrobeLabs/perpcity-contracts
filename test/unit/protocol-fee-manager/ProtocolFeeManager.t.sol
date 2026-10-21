// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../Base.sol";
import {Ownable} from "solady/src/auth/Ownable.sol";
import {IProtocolFeeManager} from "src/interfaces/IProtocolFeeManager.sol";
import {MAX_PROTOCOL_FEE} from "src/libraries/Constants.sol";

contract ProtocolFeeManagerTest is Base {
    uint256 internal constant VALID_NEW_PROTOCOL_FEE = MAX_PROTOCOL_FEE - 1;

    function test_setProtocolFee_Reverts_Unauthorized() public {
        vm.expectRevert(Ownable.Unauthorized.selector);
        protocolFeeManager.setProtocolFee(VALID_NEW_PROTOCOL_FEE);
    }

    function test_setProtocolFee_Reverts_ProtocolFeeTooHigh() public {
        vm.prank(users.owner);
        vm.expectRevert(IProtocolFeeManager.ProtocolFeeTooHigh.selector);
        protocolFeeManager.setProtocolFee(uint256(MAX_PROTOCOL_FEE) + 1);
    }

    function test_setProtocolFee() public {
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

    function test_canCollectProtocolFees() public view {
        assertTrue(protocolFeeManager.canCollectProtocolFees(users.owner));
        assertFalse(protocolFeeManager.canCollectProtocolFees(users.attacker));
    }
}
