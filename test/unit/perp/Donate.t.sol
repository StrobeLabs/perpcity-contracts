// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "../../../src/Perp.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "../../../src/libraries/Constants.sol";
import "../../../src/libraries/Errors.sol";
import "../../../src/libraries/Structs.sol";
import {PermissionlessDonationsEnabledSet} from "../../../src/libraries/Events.sol";
import {console2} from "forge-std/console2.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";

contract DonateTest is Base {
    using SafeTransferLib for address;
    using SafeCastLib for *;
    using FixedPointMathLib for *;

    Perp public perp;
    uint256 public taker1PosId;
    uint256 public insuranceFundBalanceBefore;

    address public immutable NEW_OWNER = makeAddr("NEW_OWNER");

    function setUp() public override {
        super.setUp();
        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
            )
        );

        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(perp), MAKER_1_MARGIN);
        perp.openMaker(maker1Params);
        vm.stopPrank();

        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        taker1PosId = perp.openTaker(taker1Params);
        vm.stopPrank();

        insuranceFundBalanceBefore = perp.feeFund().insurance;
    }

    function enablePermissionlessDonations(Perp perp_) internal {
        vm.prank(PERP_OWNER);
        perp_.setPermissionlessDonationsEnabled(true);
    }

    function donateFrom(Perp perp_, address donor, uint128 amount) internal {
        deal(USDC, donor, amount);
        vm.startPrank(donor);
        USDC.safeApprove(address(perp_), amount);
        perp_.donate(amount);
        vm.stopPrank();
    }

    function expectDonateRevertsRestricted(Perp perp_, address donor) internal {
        deal(USDC, donor, DONATION_AMOUNT);
        vm.startPrank(donor);
        USDC.safeApprove(address(perp_), DONATION_AMOUNT);
        vm.expectRevert(DonationsRestricted.selector);
        perp_.donate(DONATION_AMOUNT);
        vm.stopPrank();
    }

    /* DONATION ACCOUNTING */

    function test_donate() public {
        enablePermissionlessDonations(perp);
        donateFrom(perp, DONOR, DONATION_AMOUNT);

        uint128 insuranceFundBalanceAfter = perp.feeFund().insurance;
        assertEq(insuranceFundBalanceAfter, insuranceFundBalanceBefore + DONATION_AMOUNT);
    }

    function test_donate_WhileBadDebt() public {
        updateBeacon(INITIAL_INDEX * 1 / 2);
        perp.touch();

        skip(1 hours);
        perp.touch();

        skip(1 days);
        perp.touch();

        vm.startPrank(LIQUIDATOR);
        perp.liquidateTaker(
            taker1PosId, BACKSTOP_RECIPIENT, int256(position(perp, taker1PosId).delta.amount0()).abs().toUint128()
        );
        vm.stopPrank();

        uint128 badDebtBefore = perp.solvencyState().badDebt;

        enablePermissionlessDonations(perp);
        donateFrom(perp, DONOR, DONATION_AMOUNT);

        uint128 badDebtAfter = perp.solvencyState().badDebt;
        assertLt(badDebtAfter, badDebtBefore);
    }

    function test_donate_Reverts_ZeroAmount() public {
        vm.prank(PERP_OWNER);
        vm.expectRevert(ZeroAmount.selector);
        perp.donate(0);
    }

    /* DONATION ACCESS CONTROL */

    function test_permissionlessDonationsEnabled_DefaultsToFalse() public view {
        assertFalse(perp.permissionlessDonationsEnabled());
    }

    function test_donate_OwnerCanDonateWhileRestricted() public {
        donateFrom(perp, PERP_OWNER, DONATION_AMOUNT);

        assertEq(perp.feeFund().insurance, insuranceFundBalanceBefore + DONATION_AMOUNT);
    }

    function test_donate_Reverts_DonationsRestricted() public {
        expectDonateRevertsRestricted(perp, DONOR);
    }

    function test_donate_Reverts_DonationsRestricted_BeforeZeroAmount() public {
        vm.prank(DONOR);
        vm.expectRevert(DonationsRestricted.selector);
        perp.donate(0);
    }

    function test_donate_Reverts_DonationsRestricted_AfterDisabled() public {
        enablePermissionlessDonations(perp);
        vm.prank(PERP_OWNER);
        perp.setPermissionlessDonationsEnabled(false);

        expectDonateRevertsRestricted(perp, DONOR);
    }

    function test_setPermissionlessDonationsEnabled() public {
        vm.prank(PERP_OWNER);
        perp.setPermissionlessDonationsEnabled(true);
        assertTrue(perp.permissionlessDonationsEnabled());

        vm.prank(PERP_OWNER);
        perp.setPermissionlessDonationsEnabled(false);
        assertFalse(perp.permissionlessDonationsEnabled());
    }

    function test_setPermissionlessDonationsEnabled_EmitsEvent() public {
        vm.prank(PERP_OWNER);
        vm.expectEmit(address(perp));
        emit PermissionlessDonationsEnabledSet(true);
        perp.setPermissionlessDonationsEnabled(true);
    }

    function test_setPermissionlessDonationsEnabled_Reverts_Unauthorized() public {
        vm.expectRevert(Ownable.Unauthorized.selector);
        perp.setPermissionlessDonationsEnabled(true);
    }

    function test_setPermissionlessDonationsEnabled_IsPerMarket() public {
        Perp perp2 = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER,
                address(marketGovernor),
                modules,
                EMA_WINDOW,
                LATENCY,
                bytes32("salt2"),
                openWithdrawalConfig()
            )
        );

        enablePermissionlessDonations(perp2);
        assertTrue(perp2.permissionlessDonationsEnabled());
        assertFalse(perp.permissionlessDonationsEnabled());

        donateFrom(perp2, DONOR, DONATION_AMOUNT);
        assertEq(perp2.feeFund().insurance, DONATION_AMOUNT);

        expectDonateRevertsRestricted(perp, DONOR);
    }

    function test_donate_OwnershipTransferTransfersDonationControl() public {
        vm.prank(PERP_OWNER);
        perp.transferOwnership(NEW_OWNER);

        donateFrom(perp, NEW_OWNER, DONATION_AMOUNT);
        assertEq(perp.feeFund().insurance, insuranceFundBalanceBefore + DONATION_AMOUNT);

        expectDonateRevertsRestricted(perp, PERP_OWNER);

        vm.prank(PERP_OWNER);
        vm.expectRevert(Ownable.Unauthorized.selector);
        perp.setPermissionlessDonationsEnabled(true);

        vm.prank(NEW_OWNER);
        perp.setPermissionlessDonationsEnabled(true);
        assertTrue(perp.permissionlessDonationsEnabled());
    }
}
