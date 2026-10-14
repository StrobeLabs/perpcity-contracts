// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerp} from "src/interfaces/IPerp.sol";
import {Base} from "../../Base.sol";
import {Perp} from "src/Perp.sol";
import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import "src/libraries/Structs.sol";
import {Ownable} from "solady/src/auth/Ownable.sol";

contract DonateTest is Base {
    using SafeTransferLib for address;

    uint256 public insuranceFundBalanceBefore;

    address public immutable NEW_OWNER = makeAddr("NEW_OWNER");

    function setUp() public override {
        super.setUp();
        openMaker1();
        openTaker1();

        insuranceFundBalanceBefore = perp.feeFund().insurance;
    }

    function enablePermissionlessDonations(Perp perp_) internal {
        vm.prank(users.perpOwner);
        perp_.setPermissionlessDonationsEnabled(true);
    }

    function donateFrom(Perp perp_, address donor, uint128 amount) internal {
        deal(USDC, donor, amount);
        vm.prank(donor);
        perp_.donate(amount);
    }

    function expectDonateRevertsRestricted(Perp perp_, address donor) internal {
        deal(USDC, donor, DONATION_AMOUNT);
        vm.prank(donor);
        vm.expectRevert(Errors.DonationsRestricted.selector);
        perp_.donate(DONATION_AMOUNT);
    }

    /* DONATION ACCOUNTING */

    function test_donate() public {
        enablePermissionlessDonations(perp);
        donateFrom(perp, users.donor, DONATION_AMOUNT);

        uint128 insuranceFundBalanceAfter = perp.feeFund().insurance;
        assertEq(insuranceFundBalanceAfter, insuranceFundBalanceBefore + DONATION_AMOUNT);
    }

    function test_donate_WhileBadDebt() public {
        moveIndexAndSettle(perp, INITIAL_INDEX * 1 / 2, 1 days);

        uint128 perpAmount = fullTakerAmount(posIds.taker1);
        vm.prank(users.liquidator);
        perp.liquidateTaker(posIds.taker1, users.liquidationFeeRecipient, perpAmount);

        uint128 badDebtBefore = perp.solvencyState().badDebt;

        enablePermissionlessDonations(perp);
        donateFrom(perp, users.donor, DONATION_AMOUNT);

        uint128 badDebtAfter = perp.solvencyState().badDebt;
        assertLt(badDebtAfter, badDebtBefore);
    }

    function test_donate_Reverts_ZeroAmount() public {
        vm.prank(users.perpOwner);
        vm.expectRevert(Errors.ZeroAmount.selector);
        perp.donate(0);
    }

    /* DONATION ACCESS CONTROL */

    function test_permissionlessDonationsEnabled_DefaultsToFalse() public view {
        assertFalse(perp.permissionlessDonationsEnabled());
    }

    function test_donate_OwnerCanDonateWhileRestricted() public {
        donateFrom(perp, users.perpOwner, DONATION_AMOUNT);

        assertEq(perp.feeFund().insurance, insuranceFundBalanceBefore + DONATION_AMOUNT);
    }

    function test_donate_Reverts_DonationsRestricted() public {
        expectDonateRevertsRestricted(perp, users.donor);
    }

    function test_donate_Reverts_DonationsRestricted_BeforeZeroAmount() public {
        vm.prank(users.donor);
        vm.expectRevert(Errors.DonationsRestricted.selector);
        perp.donate(0);
    }

    function test_donate_Reverts_DonationsRestricted_AfterDisabled() public {
        enablePermissionlessDonations(perp);
        vm.prank(users.perpOwner);
        perp.setPermissionlessDonationsEnabled(false);

        expectDonateRevertsRestricted(perp, users.donor);
    }

    function test_setPermissionlessDonationsEnabled() public {
        vm.prank(users.perpOwner);
        perp.setPermissionlessDonationsEnabled(true);
        assertTrue(perp.permissionlessDonationsEnabled());

        vm.prank(users.perpOwner);
        perp.setPermissionlessDonationsEnabled(false);
        assertFalse(perp.permissionlessDonationsEnabled());
    }

    function test_setPermissionlessDonationsEnabled_EmitsEvent() public {
        vm.prank(users.perpOwner);
        vm.expectEmit(address(perp));
        emit IPerp.PermissionlessDonationsEnabledSet(true);
        perp.setPermissionlessDonationsEnabled(true);
    }

    function test_setPermissionlessDonationsEnabled_Reverts_Unauthorized() public {
        vm.expectRevert(Ownable.Unauthorized.selector);
        perp.setPermissionlessDonationsEnabled(true);
    }

    function test_setPermissionlessDonationsEnabled_IsPerMarket() public {
        Perp perp2 = createPerp(modules);

        enablePermissionlessDonations(perp2);
        assertTrue(perp2.permissionlessDonationsEnabled());
        assertFalse(perp.permissionlessDonationsEnabled());

        donateFrom(perp2, users.donor, DONATION_AMOUNT);
        assertEq(perp2.feeFund().insurance, DONATION_AMOUNT);

        expectDonateRevertsRestricted(perp, users.donor);
    }

    function test_donate_OwnershipTransferTransfersDonationControl() public {
        vm.prank(users.perpOwner);
        perp.transferOwnership(NEW_OWNER);

        vm.prank(NEW_OWNER);
        USDC.safeApprove(address(perp), DONATION_AMOUNT);
        donateFrom(perp, NEW_OWNER, DONATION_AMOUNT);
        assertEq(perp.feeFund().insurance, insuranceFundBalanceBefore + DONATION_AMOUNT);

        expectDonateRevertsRestricted(perp, users.perpOwner);

        vm.prank(users.perpOwner);
        vm.expectRevert(Ownable.Unauthorized.selector);
        perp.setPermissionlessDonationsEnabled(true);

        vm.prank(NEW_OWNER);
        perp.setPermissionlessDonationsEnabled(true);
        assertTrue(perp.permissionlessDonationsEnabled());
    }
}
