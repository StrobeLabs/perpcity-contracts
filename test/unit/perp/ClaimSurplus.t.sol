// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { SafeTransferLib } from "solady/src/utils/SafeTransferLib.sol";
import { IPerp } from "src/interfaces/IPerp.sol";
import { USDC } from "src/libraries/Constants.sol";
import { Errors } from "src/libraries/Errors.sol";
import { FeeFund } from "src/libraries/Structs.sol";
import { Perp } from "src/Perp.sol";

import { Base } from "../../Base.sol";

contract ClaimSurplusTest is Base {
    using SafeTransferLib for address;

    // unaccounted USDC sent to the market in the revert tests
    uint256 internal constant SURPLUS = 1e6;

    /// @dev Empties the controller's bucket, so any payout routed through it would escrow: a recipient receiving a
    /// claim in full proves `claimSurplus` bypasses the controller.
    function setUp() public override {
        super.setUp();
        vm.prank(users.perpOwner);
        controller.lowerRateLimit(0, 0);
        openMaker1();
        openTaker1();
    }

    // Reverts

    function test_claimSurplus_Reverts_NoSurplus() public {
        assertEq(USDC.balanceOf(address(perp)), perp.accountedTvl());
        vm.expectRevert(Errors.NoSurplus.selector);
        vm.prank(address(governor));
        perp.claimSurplus(users.feeRecipient);
    }

    function test_claimSurplus_Reverts_NotGovernor() public {
        _gift(SURPLUS);
        expectRevert_NotGovernor(abi.encodeCall(Perp.claimSurplus, (users.feeRecipient)));
    }

    function test_claimSurplus_Reverts_Abdicated() public {
        _gift(SURPLUS);
        vm.prank(address(governor));
        perp.abdicate(Perp.claimSurplus.selector);
        vm.expectRevert(Errors.Abdicated.selector);
        vm.prank(address(governor));
        perp.claimSurplus(users.feeRecipient);
    }

    function test_claimSurplus_Reverts_ZeroAddress() public {
        _gift(SURPLUS);
        vm.expectRevert(Errors.ZeroAddress.selector);
        vm.prank(address(governor));
        perp.claimSurplus(address(0));
    }

    // Happy paths

    function test_claimSurplus_TransfersOnlySurplus() public {
        assertGt(perp.solvencyState().totalMargin, 0);
        FeeFund memory feeFund = perp.feeFund();
        assertGt(feeFund.insurance, 0);
        assertGt(feeFund.creatorFees, 0);
        assertGt(feeFund.protocolFees, 0);
        uint256 newCap = perp.accountedTvl() / 2;
        vm.prank(users.perpOwner);
        perp.lowerTvlCap(newCap);
        _assertClaim(1000e6);
    }

    function test_claimSurplus_OneAtom() public {
        _assertClaim(1);
    }

    // Helpers

    function _gift(uint256 amount) internal {
        deal(USDC, address(perp), USDC.balanceOf(address(perp)) + amount);
    }

    function _assertClaim(uint256 amount) internal {
        uint256 accountedBefore = perp.accountedTvl();
        uint256 recipientBefore = USDC.balanceOf(users.feeRecipient);
        bytes memory booksBefore = abi.encode(perp.solvencyState(), perp.feeFund());
        uint256 nextClaimBefore = controller.nextClaimId();
        uint256 reservedBefore = controller.totalReserved();
        uint256 escrowBefore = USDC.balanceOf(address(controller));
        _gift(amount);
        assertEq(perp.accountedTvl(), accountedBefore, "unsolicited USDC is not an accounted claim");
        vm.expectEmit(address(perp));
        emit IPerp.SurplusRecovered(users.feeRecipient, amount);
        vm.prank(address(governor));
        assertEq(perp.claimSurplus(users.feeRecipient), amount);
        assertEq(USDC.balanceOf(users.feeRecipient), recipientBefore + amount);
        assertEq(USDC.balanceOf(address(perp)), accountedBefore);
        assertEq(perp.accountedTvl(), accountedBefore);
        assertEq(abi.encode(perp.solvencyState(), perp.feeFund()), booksBefore);
        assertEq(controller.nextClaimId(), nextClaimBefore);
        assertEq(controller.totalReserved(), reservedBefore);
        assertEq(USDC.balanceOf(address(controller)), escrowBefore);

        vm.expectRevert(Errors.NoSurplus.selector);
        vm.prank(address(governor));
        perp.claimSurplus(users.feeRecipient);
    }
}
