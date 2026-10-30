// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { SafeTransferLib } from "solady/src/utils/SafeTransferLib.sol";
import { IPerp } from "src/interfaces/IPerp.sol";
import { USDC } from "src/libraries/Constants.sol";
import { SolvencyState } from "src/libraries/Structs.sol";

import { Base } from "../../Base.sol";

/// @dev donate repays debt before crediting insurance; entry guards live in Donate.t.sol.
/// This suite owns recapitalization arithmetic; action suites do not repeat the branch matrix.
contract DonateSolvencyTest is Base {
    uint128 internal constant INITIAL_BAD_DEBT = 50e6;
    uint128 internal constant INITIAL_TOTAL_MARGIN = 100e6;

    function setUp() public override {
        super.setUp();
        perp.setRawPermissionlessDonationsEnabled(true);
        perp.setRawTvlCap(type(uint256).max);
        perp.setSolvencyState(SolvencyState(INITIAL_BAD_DEBT, INITIAL_TOTAL_MARGIN));
        deal(USDC, address(perp), INITIAL_TOTAL_MARGIN);
    }

    // Happy paths

    function test_donate_BelowBadDebtCreditsRepaidAmountToTotalMargin() public {
        _donate(20e6);

        _assertAccounting(30e6, 120e6, 0, 120e6);
        assertEq(
            uint256(perp.solvencyState().totalMargin) + perp.solvencyState().badDebt,
            uint256(INITIAL_TOTAL_MARGIN) + INITIAL_BAD_DEBT,
            "active claim base conserved"
        );
    }

    function test_donate_EqualToBadDebtFullyRestoresTotalMargin() public {
        _donate(INITIAL_BAD_DEBT);

        _assertAccounting(0, 150e6, 0, 150e6);
    }

    function test_donate_AboveBadDebtCreditsOnlyExcessToInsurance() public {
        _donate(70e6);

        _assertAccounting(0, 150e6, 20e6, 170e6);
        assertEq(
            uint256(perp.solvencyState().totalMargin) + perp.feeFund().insurance,
            SafeTransferLib.balanceOf(USDC, address(perp)),
            "active and reserve buckets match collateral"
        );
    }

    // Helpers

    function _donate(uint128 amount) internal {
        deal(USDC, users.donor, amount);
        vm.startPrank(users.donor);
        SafeTransferLib.safeApprove(USDC, address(perp), amount);
        vm.expectEmit(address(perp));
        emit IPerp.Donated(
            users.donor,
            amount,
            amount < INITIAL_BAD_DEBT ? INITIAL_BAD_DEBT - amount : 0,
            uint80(amount > INITIAL_BAD_DEBT ? amount - INITIAL_BAD_DEBT : 0)
        );
        perp.donate(amount);
        vm.stopPrank();
        assertEq(SafeTransferLib.balanceOf(USDC, users.donor), 0);
    }

    function _assertAccounting(uint128 badDebt, uint128 totalMargin, uint80 insurance, uint256 balance) internal view {
        SolvencyState memory solvency = perp.solvencyState();
        assertEq(solvency, SolvencyState(badDebt, totalMargin));
        assertEq(perp.feeFund().insurance, insurance, "insurance");
        assertEq(SafeTransferLib.balanceOf(USDC, address(perp)), balance, "USDC balance");
    }
}
