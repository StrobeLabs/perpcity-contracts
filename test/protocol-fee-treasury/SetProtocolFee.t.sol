// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../Base.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";
import {IProtocolFeeTreasury} from "../../src/interfaces/IProtocolFeeTreasury.sol";

contract SetProtocolFeeTest is Base {
    uint256 public constant VALID_NEW_PROTOCOL_FEE = 0.01e6; // 1%

    function test_setProtocolFee() public {
        assertLe(VALID_NEW_PROTOCOL_FEE, MAX_PROTOCOL_FEE);

        vm.prank(owner);
        protocolFeeTreasury.setProtocolFee(VALID_NEW_PROTOCOL_FEE);

        assertEq(protocolFeeTreasury.protocolFee(), VALID_NEW_PROTOCOL_FEE);
    }

    function test_setProtocolFee_reverts_Unauthorized() public {
        assertLe(VALID_NEW_PROTOCOL_FEE, MAX_PROTOCOL_FEE);

        vm.expectRevert(Ownable.Unauthorized.selector);
        protocolFeeTreasury.setProtocolFee(VALID_NEW_PROTOCOL_FEE);
    }

    function test_setProtocolFee_reverts_ProtocolFeeTooHigh() public {
        vm.expectRevert(IProtocolFeeTreasury.ProtocolFeeTooHigh.selector);
        vm.prank(owner);
        protocolFeeTreasury.setProtocolFee(MAX_PROTOCOL_FEE + 1);
    }

    function test_setProtocolFee_emits_ProtocolFeeSet() public {
        vm.expectEmit(address(protocolFeeTreasury));
        emit IProtocolFeeTreasury.ProtocolFeeSet(VALID_NEW_PROTOCOL_FEE);

        vm.prank(owner);
        protocolFeeTreasury.setProtocolFee(VALID_NEW_PROTOCOL_FEE);
    }
}
