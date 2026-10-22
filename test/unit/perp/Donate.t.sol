// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerp} from "src/interfaces/IPerp.sol";
import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import {Base} from "../../Base.sol";
import {Perp} from "src/Perp.sol";
import "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import "src/libraries/Structs.sol";

contract DonateTest is Base {
    using SafeTransferLib for address;

    function setUp() public override {
        super.setUp();
        openMaker1();
        openTaker1();
    }

    // Reverts

    function test_donate_Reverts_ZeroAmount() public {
        vm.prank(users.perpOwner);
        vm.expectRevert(Errors.ZeroAmount.selector);
        perp.donate(0);
    }

    function test_donate_Reverts_DonationsRestricted() public {
        expectDonateRevertsRestricted(perp, users.donor);
    }

    function test_setPermissionlessDonationsEnabled_Reverts_Unauthorized() public {
        expectRevert_NotOwner(abi.encodeCall(Perp.setPermissionlessDonationsEnabled, (true)));
    }

    // Happy paths

    function test_donate() public {
        enablePermissionlessDonations(perp);
        donateFrom(perp, users.donor, DONATION_AMOUNT);
    }

    function test_permissionlessDonationsEnabled_DefaultsToFalse() public view {
        assertFalse(perp.permissionlessDonationsEnabled());
    }

    function test_donate_OwnerCanDonateWhileRestricted() public {
        donateFrom(perp, users.perpOwner, DONATION_AMOUNT);
    }

    function test_setPermissionlessDonationsEnabled() public {
        vm.expectEmit(address(perp));
        emit IPerp.PermissionlessDonationsEnabledSet(true);
        vm.prank(users.perpOwner);
        perp.setPermissionlessDonationsEnabled(true);
        assertTrue(perp.permissionlessDonationsEnabled());

        vm.expectEmit(address(perp));
        emit IPerp.PermissionlessDonationsEnabledSet(false);
        vm.prank(users.perpOwner);
        perp.setPermissionlessDonationsEnabled(false);
        assertFalse(perp.permissionlessDonationsEnabled());
    }

    // Helpers

    function enablePermissionlessDonations(Perp _perp) internal {
        vm.prank(users.perpOwner);
        _perp.setPermissionlessDonationsEnabled(true);
    }

    function donateFrom(Perp _perp, address donor, uint128 amount) internal {
        SolvencyState memory beforeState = _perp.solvencyState();
        FeeFund memory expectedFund = _perp.feeFund();
        uint128 repaid = amount < beforeState.badDebt ? amount : beforeState.badDebt;
        expectedFund.insurance += uint80(amount - repaid);
        uint256 donorBefore = USDC.balanceOf(donor);
        uint256 perpBefore = USDC.balanceOf(address(_perp));
        vm.expectEmit(address(_perp));
        emit IPerp.Donated(donor, amount, beforeState.badDebt - repaid, expectedFund.insurance);
        vm.prank(donor);
        _perp.donate(amount);
        assertEq(USDC.balanceOf(donor), donorBefore - amount);
        assertEq(USDC.balanceOf(address(_perp)), perpBefore + amount);
        assertEq(_perp.solvencyState().badDebt, beforeState.badDebt - repaid);
        assertEq(_perp.solvencyState().totalMargin, beforeState.totalMargin + repaid);
        assertEq(abi.encode(_perp.feeFund()), abi.encode(expectedFund));
    }

    function expectDonateRevertsRestricted(Perp _perp, address donor) internal {
        vm.prank(donor);
        vm.expectRevert(Errors.DonationsRestricted.selector);
        _perp.donate(DONATION_AMOUNT);
    }
}
