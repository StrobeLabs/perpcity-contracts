// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerpManager} from "../src/interfaces/IPerpManager.sol";
import {PerpManagerTestBase} from "./base/PerpManagerTestBase.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";

contract ProtocolFeeTest is PerpManagerTestBase {
    /// @dev fees are always set by the owner in this test
    function testFuzz_SetProtocolFee(uint24 nextProtocolFee1, uint24 nextProtocolFee2) public {
        uint24 protocolFeeBefore = perpManager.protocolFee();

        // test setting first protocol fee
        bool isFee1TooLarge = nextProtocolFee1 > perpManager.MAX_PROTOCOL_FEE();
        if (isFee1TooLarge) vm.expectRevert(IPerpManager.FeeTooLarge.selector);

        vm.prank(owner);
        perpManager.setProtocolFee(nextProtocolFee1);

        uint24 protocolFeeAfterFirstSet = isFee1TooLarge ? protocolFeeBefore : nextProtocolFee1;
        assertEq(perpManager.protocolFee(), protocolFeeAfterFirstSet);

        // test setting second protocol fee
        bool isFee2TooLarge = nextProtocolFee2 > perpManager.MAX_PROTOCOL_FEE();
        if (isFee2TooLarge) vm.expectRevert(IPerpManager.FeeTooLarge.selector);

        vm.prank(owner);
        perpManager.setProtocolFee(nextProtocolFee2);

        uint24 protocolFeeAfterSecondSet = isFee2TooLarge ? protocolFeeAfterFirstSet : nextProtocolFee2;
        assertEq(perpManager.protocolFee(), protocolFeeAfterSecondSet);
    }

    function test_SetProtocolFee_Reverts_Unauthorized() public {
        address caller = vm.randomAddress();
        vm.assume(caller != owner);
        uint24 maxProtocolFee = perpManager.MAX_PROTOCOL_FEE();

        vm.expectRevert(Ownable.Unauthorized.selector);

        vm.prank(caller);
        perpManager.setProtocolFee(maxProtocolFee);
    }

    function test_SetProtocolFee_Reverts_FeeTooLarge() public {
        uint24 maxProtocolFee = perpManager.MAX_PROTOCOL_FEE();
        uint24 nextProtocolFee = uint24(vm.randomUint(maxProtocolFee + 1, type(uint24).max));

        vm.expectRevert(IPerpManager.FeeTooLarge.selector);

        vm.prank(owner);
        perpManager.setProtocolFee(nextProtocolFee);
    }

    // TODO: test collectProtocolFee scenarios
}
