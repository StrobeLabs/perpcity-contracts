// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { SafeCastLib } from "solady/src/utils/SafeCastLib.sol";

import { SafeTransferLib } from "solady/src/utils/SafeTransferLib.sol";
import { IPerp } from "src/interfaces/IPerp.sol";
import { USDC } from "src/libraries/Constants.sol";
import { Errors } from "src/libraries/Errors.sol";
import { FeeFund, SolvencyState } from "src/libraries/Structs.sol";
import { Perp } from "src/Perp.sol";

import { Base } from "../../Base.sol";

contract DonateTest is Base {
    using SafeCastLib for *;
    using SafeTransferLib for address;

    uint128 internal constant DONATION_AMOUNT = 100e6;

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
        vm.prank(users.donor);
        vm.expectRevert(Errors.DonationsRestricted.selector);
        perp.donate(DONATION_AMOUNT);
    }

    function test_setPermissionlessDonationsEnabled_Reverts_NotOwner() public {
        expectRevert_NotOwner(abi.encodeCall(Perp.setPermissionlessDonationsEnabled, (true)));
    }

    // Happy paths

    function test_donate() public {
        _enablePermissionlessDonations();
        _donate(users.donor, DONATION_AMOUNT);
    }

    function test_permissionlessDonationsEnabled_DefaultsToFalse() public view {
        assertFalse(perp.permissionlessDonationsEnabled());
    }

    function test_donate_OwnerCanDonateWhileRestricted() public {
        _donate(users.perpOwner, DONATION_AMOUNT);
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

    function _enablePermissionlessDonations() internal {
        vm.prank(users.perpOwner);
        perp.setPermissionlessDonationsEnabled(true);
    }

    /// @dev Donates `amount` as `donor` and asserts the bad-debt repayment, insurance credit and transfer.
    function _donate(address donor, uint128 amount) internal {
        SolvencyState memory beforeState = perp.solvencyState();
        FeeFund memory expectedFund = perp.feeFund();
        uint128 repaid = amount < beforeState.badDebt ? amount : beforeState.badDebt;
        expectedFund.insurance += uint80(amount - repaid);
        uint256 donorBefore = USDC.balanceOf(donor);
        uint256 perpBefore = USDC.balanceOf(address(perp));
        vm.expectEmit(address(perp));
        emit IPerp.Donated(donor, amount, beforeState.badDebt - repaid, expectedFund.insurance);
        vm.prank(donor);
        perp.donate(amount);
        assertEq(USDC.balanceOf(donor), donorBefore - amount);
        assertEq(USDC.balanceOf(address(perp)), perpBefore + amount);
        SolvencyState memory expectedSolvency = SolvencyState({
            badDebt: (beforeState.badDebt - repaid).toUint128(),
            totalMargin: (beforeState.totalMargin + repaid).toUint128()
        });
        assertEq(perp.solvencyState(), expectedSolvency);
        assertEq(perp.feeFund(), expectedFund);
    }
}
