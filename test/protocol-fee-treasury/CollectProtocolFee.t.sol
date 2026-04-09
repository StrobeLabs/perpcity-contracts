// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../Base.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {USDC} from "../../src/libraries/Constants.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";

contract CollectProtocolFeeTest is Base {
    uint256 public constant FEES_ACCRUED = 1000e6; // $1000
    address public immutable RECIPIENT = makeAddr("recipient");

    function test_collectProtocolFee() public {
        uint256 ownerBalanceBefore = SafeTransferLib.balanceOf(USDC, owner);
        uint256 recipientBalanceBefore = SafeTransferLib.balanceOf(USDC, RECIPIENT);

        deal(USDC, address(protocolFeeTreasury), FEES_ACCRUED);

        vm.prank(owner);
        protocolFeeTreasury.collectProtocolFees(RECIPIENT);

        uint256 treasuryBalanceAfter = SafeTransferLib.balanceOf(USDC, address(protocolFeeTreasury));
        uint256 ownerBalanceAfter = SafeTransferLib.balanceOf(USDC, owner);
        uint256 recipientBalanceAfter = SafeTransferLib.balanceOf(USDC, RECIPIENT);

        assertEq(treasuryBalanceAfter, 0);
        assertEq(ownerBalanceAfter, ownerBalanceBefore);
        assertEq(recipientBalanceAfter, recipientBalanceBefore + FEES_ACCRUED);
    }

    function test_collectProtocolFee_reverts_Unauthorized() public {
        vm.expectRevert(Ownable.Unauthorized.selector);
        protocolFeeTreasury.collectProtocolFees(RECIPIENT);
    }
}
