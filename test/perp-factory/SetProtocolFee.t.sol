// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../Base.sol";
import {MAX_PROTOCOL_FEE} from "../../src/libraries/Constants.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";
import {IPerpFactory} from "../../src/interfaces/IPerpFactory.sol";

contract SetProtocolFeeTest is Base {
    uint256 public constant VALID_NEW_PROTOCOL_FEE = 0.01e6; // 1%

    function test_setProtocolFee() public {
        assertLe(VALID_NEW_PROTOCOL_FEE, MAX_PROTOCOL_FEE);

        vm.prank(owner);
        perpFactory.setProtocolFee(VALID_NEW_PROTOCOL_FEE);

        assertEq(perpFactory.protocolFee(), VALID_NEW_PROTOCOL_FEE);
    }

    function test_setProtocolFee_reverts_Unauthorized() public {
        assertLe(VALID_NEW_PROTOCOL_FEE, MAX_PROTOCOL_FEE);

        vm.expectRevert(Ownable.Unauthorized.selector);
        perpFactory.setProtocolFee(VALID_NEW_PROTOCOL_FEE);
    }

    function test_setProtocolFee_reverts_ProtocolFeeTooHigh() public {
        vm.expectRevert(IPerpFactory.ProtocolFeeTooHigh.selector);
        vm.prank(owner);
        perpFactory.setProtocolFee(MAX_PROTOCOL_FEE + 1);
    }

    function test_setProtocolFee_emits_ProtocolFeeSet() public {
        vm.expectEmit(address(perpFactory));
        emit IPerpFactory.ProtocolFeeSet(VALID_NEW_PROTOCOL_FEE);

        vm.prank(owner);
        perpFactory.setProtocolFee(VALID_NEW_PROTOCOL_FEE);
    }
}
