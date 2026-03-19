// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../Base.sol";
import {IPerp} from "../../src/interfaces/IPerp.sol";
import {Perp} from "../../src/Perp.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {USDC} from "../../src/libraries/Constants.sol";

contract CollectFeesTest is Base {
    function test_collectFees_success_transfers_creator_fees_to_fee_recipient() public {
        (, Perp perp,) = deployBeaconAndPerp();
        openMaker(perp);

        deal(USDC, OPEN_TAKER_CALLER, TAKER_MARGIN);
        vm.startPrank(OPEN_TAKER_CALLER);
        SafeTransferLib.safeApprove(USDC, address(perp), TAKER_MARGIN);
        perp.openTaker(TAKER_HOLDER, TAKER_MARGIN, TAKER_LONG_PERP_DELTA, MAX_AMT1_IN);
        vm.stopPrank();

        (, uint128 uncollectedFees) = perp.feeFund();
        uint256 recipientBalanceBefore = SafeTransferLib.balanceOf(USDC, FEE_RECIPIENT);

        vm.prank(FEE_RECIPIENT);
        perp.collectFees(FEE_RECIPIENT);

        (, uint128 uncollectedAfter) = perp.feeFund();
        assertEq(uncollectedAfter, 0);
        assertEq(SafeTransferLib.balanceOf(USDC, FEE_RECIPIENT), recipientBalanceBefore + uncollectedFees);
    }

    function test_collectFees_reverts_for_non_fee_recipient() public {
        (, Perp perp,) = deployBeaconAndPerp();

        vm.expectRevert(IPerp.CallerNotFeeRecipient.selector);
        vm.prank(OPEN_TAKER_CALLER);
        perp.collectFees(OPEN_TAKER_CALLER);
    }

    function test_collectFees_success_after_fee_recipient_change() public {
        (, Perp perp,) = deployBeaconAndPerp();
        openMaker(perp);

        vm.prank(FEE_RECIPIENT);
        perp.setFeeRecipient(OPEN_TAKER_CALLER);

        deal(USDC, OPEN_MAKER_CALLER, TAKER_MARGIN);
        vm.startPrank(OPEN_MAKER_CALLER);
        SafeTransferLib.safeApprove(USDC, address(perp), TAKER_MARGIN);
        perp.openTaker(TAKER_HOLDER, TAKER_MARGIN, TAKER_LONG_PERP_DELTA, MAX_AMT1_IN);
        vm.stopPrank();

        (, uint128 uncollectedFees) = perp.feeFund();
        uint256 recipientBalanceBefore = SafeTransferLib.balanceOf(USDC, OPEN_TAKER_CALLER);

        vm.prank(OPEN_TAKER_CALLER);
        perp.collectFees(OPEN_TAKER_CALLER);

        assertEq(SafeTransferLib.balanceOf(USDC, OPEN_TAKER_CALLER), recipientBalanceBefore + uncollectedFees);
    }
}
