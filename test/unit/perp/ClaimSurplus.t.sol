// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../Base.sol";
import {Perp} from "src/Perp.sol";
import {IPerp} from "src/interfaces/IPerp.sol";
import {WithdrawalController} from "src/WithdrawalController.sol";
import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import "src/libraries/Constants.sol";
import "src/libraries/Structs.sol";
import {Errors} from "src/libraries/Errors.sol";

contract ClaimSurplusTest is Base {
    using SafeTransferLib for address;
    WithdrawalController internal controller;

    function setUp() public override {
        super.setUp();
        perp = createPerp(
            modules, WithdrawalConfig({capacity: 50e6, refillPerSecond: 0, challengeWindow: CHALLENGE_WINDOW})
        );
        controller = WithdrawalController(perp.withdrawalController());
        openMaker1();
        openTaker1();
    }

    // Reverts

    function test_claimSurplus_Reverts_NoSurplus() public {
        assertEq(USDC.balanceOf(address(perp)), perp.accountedTvl());
        vm.expectRevert(Errors.NoSurplus.selector);
        vm.prank(address(marketGovernor));
        perp.claimSurplus(users.feeRecipient);
    }

    function test_claimSurplus_Reverts_OwnerAndStranger() public {
        gift(1e6);
        expectRevert_NotGovernor(abi.encodeCall(Perp.claimSurplus, (users.feeRecipient)));
    }

    function test_claimSurplus_Reverts_Abdicated() public {
        gift(1e6);
        vm.prank(address(marketGovernor));
        perp.abdicate(Perp.claimSurplus.selector);
        vm.expectRevert(Errors.Abdicated.selector);
        vm.prank(address(marketGovernor));
        perp.claimSurplus(users.feeRecipient);
    }

    function test_claimSurplus_Reverts_ZeroRecipient() public {
        gift(1e6);
        vm.expectRevert(Errors.ZeroAddress.selector);
        vm.prank(address(marketGovernor));
        perp.claimSurplus(address(0));
    }

    // Happy paths

    function test_claimSurplus_transfersOnlySurplus() public {
        assertGt(perp.solvencyState().totalMargin, 0);
        FeeFund memory feeFund = perp.feeFund();
        assertGt(feeFund.insurance, 0);
        assertGt(feeFund.creatorFees, 0);
        assertGt(feeFund.protocolFees, 0);
        assertClaim(1_000e6);
    }

    function test_claimSurplus_OneAtom() public {
        assertClaim(1);
    }

    // Helpers

    function gift(uint256 amount) internal {
        deal(USDC, address(perp), USDC.balanceOf(address(perp)) + amount);
    }

    function assertClaim(uint256 amount) internal {
        uint256 accountedBefore = perp.accountedTvl();
        uint256 recipientBefore = USDC.balanceOf(users.feeRecipient);
        gift(amount);
        vm.expectEmit(address(perp));
        emit IPerp.SurplusRecovered(users.feeRecipient, amount);
        vm.prank(address(marketGovernor));
        assertEq(perp.claimSurplus(users.feeRecipient), amount);
        assertEq(USDC.balanceOf(users.feeRecipient), recipientBefore + amount);
        assertEq(USDC.balanceOf(address(perp)), accountedBefore);
        assertEq(perp.accountedTvl(), accountedBefore);
    }
}
