// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../Base.sol";
import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import "src/libraries/Structs.sol";
import {Ownable} from "solady/src/auth/Ownable.sol";

contract CollectFeesTest is Base {
    using SafeTransferLib for address;

    uint256 public uncollectedCreatorFees;
    uint256 public uncollectedProtocolFees;

    function setUp() public override {
        super.setUp();
        openMaker1();
        openTaker1();

        FeeFund memory feeFund = perp.feeFund();
        uncollectedCreatorFees = feeFund.creatorFees;
        uncollectedProtocolFees = feeFund.protocolFees;
    }

    function test_collectCreatorFees() public {
        uint256 feeRecipientBalanceBefore = USDC.balanceOf(users.feeRecipient);

        vm.prank(users.perpOwner);
        perp.collectCreatorFees(users.feeRecipient);

        assertEq(USDC.balanceOf(users.feeRecipient), feeRecipientBalanceBefore + uncollectedCreatorFees);
        uint80 creatorFeesAfter = perp.feeFund().creatorFees;
        assertEq(creatorFeesAfter, 0);
    }

    function test_collectCreatorFees_Reverts_Unauthorized() public {
        vm.expectRevert(Ownable.Unauthorized.selector);
        perp.collectCreatorFees(users.feeRecipient);
    }

    function test_collectProtocolFees() public {
        uint256 feeRecipientBalanceBefore = USDC.balanceOf(users.feeRecipient);

        vm.prank(users.owner);
        perp.collectProtocolFees(users.feeRecipient);

        assertEq(USDC.balanceOf(users.feeRecipient), feeRecipientBalanceBefore + uncollectedProtocolFees);
        uint80 protocolFeesAfter = perp.feeFund().protocolFees;
        assertEq(protocolFeesAfter, 0);
    }

    function test_collectProtocolFees_Reverts_UnauthorizedCaller() public {
        vm.expectRevert(Errors.UnauthorizedCaller.selector);
        perp.collectProtocolFees(users.feeRecipient);
    }
}
