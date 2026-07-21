// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";
import {IProtocolFeeManager} from "../../../src/interfaces/IProtocolFeeManager.sol";
import {MAX_PROTOCOL_FEE} from "../../../src/libraries/Constants.sol";

contract ProtocolFeeManagerTest is Base {
    uint256 public constant VALID_NEW_PROTOCOL_FEE = MAX_PROTOCOL_FEE - 1;

    function test_setProtocolFee() public {
        vm.prank(CORE_OWNER);
        PROTOCOL_FEE_MANAGER.setProtocolFee(VALID_NEW_PROTOCOL_FEE);
        assertEq(PROTOCOL_FEE_MANAGER.protocolFee(), VALID_NEW_PROTOCOL_FEE);
    }

    function test_setProtocolFee_Reverts_Unauthorized() public {
        vm.expectRevert(Ownable.Unauthorized.selector);
        PROTOCOL_FEE_MANAGER.setProtocolFee(VALID_NEW_PROTOCOL_FEE);
    }

    function test_setProtocolFee_Reverts_ProtocolFeeTooHigh() public {
        vm.expectRevert(IProtocolFeeManager.ProtocolFeeTooHigh.selector);
        vm.prank(CORE_OWNER);
        PROTOCOL_FEE_MANAGER.setProtocolFee(uint256(MAX_PROTOCOL_FEE) + 1);
    }

    function test_setProtocolFee_AcceptsOnePercentCap() public {
        vm.prank(CORE_OWNER);
        PROTOCOL_FEE_MANAGER.setProtocolFee(MAX_PROTOCOL_FEE);
        assertEq(PROTOCOL_FEE_MANAGER.protocolFee(), MAX_PROTOCOL_FEE);
    }

    function test_canCollectProtocolFees() public {
        assertTrue(PROTOCOL_FEE_MANAGER.canCollectProtocolFees(CORE_OWNER));

        address nonOwner = makeAddr("nonOwner");
        assertFalse(PROTOCOL_FEE_MANAGER.canCollectProtocolFees(nonOwner));
    }
}
