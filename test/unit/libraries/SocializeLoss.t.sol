// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { IPerp } from "src/interfaces/IPerp.sol";
import { Errors } from "src/libraries/Errors.sol";
import { SolvencyState } from "src/libraries/Structs.sol";

import { Base } from "../../Base.sol";

/// @dev Payouts through transferMargin and swap-fee accrual socialize claims against bad debt.
/// This suite owns the haircut branches; entry-point suites assert their own resulting claims and events.
contract SocializeLossTest is Base {
    // Reverts

    function test_socializeLoss_Reverts_NoSystemFunds() public {
        _seed(10, 0); // a claim above the bad debt at zero margin

        vm.expectRevert(Errors.NoSystemFunds.selector);
        perp.socializeLoss(11);
    }

    // Happy paths

    function test_socializeLoss_UsesBadDebtAndTotalMarginClaimBase() public {
        _seed(20, 100);

        vm.expectEmit(address(perp));
        emit IPerp.LossSocialized(60, 10, 10);
        uint256 remaining = perp.socializeLoss(60);

        assertEq(remaining, 50, "60 claim should receive 50 with 20 / 120 haircut");
        assertEq(perp.solvencyState().badDebt, 10, "haircut reduces bad debt by fee charged");
    }

    function test_socializeLoss_ChargesAtMostOutstandingBadDebt() public {
        _seed(10, 1);

        vm.expectEmit(address(perp));
        emit IPerp.LossSocialized(100, 10, 0);
        uint256 remaining = perp.socializeLoss(100);

        assertEq(remaining, 90, "fee capped at outstanding bad debt");
        assertEq(perp.solvencyState().badDebt, 0, "bad debt fully socialized");
    }

    function test_socializeLoss_ZeroMarginAbsorbsClaimWithinBadDebt() public {
        _seed(10, 0);

        vm.expectEmit(address(perp));
        emit IPerp.LossSocialized(4, 4, 6);
        uint256 remaining = perp.socializeLoss(4);

        assertEq(remaining, 0, "fully impaired claim pays nothing");
        assertEq(perp.solvencyState().badDebt, 6, "claim retires bad debt one for one");
    }

    function test_socializeLoss_ZeroMarginAbsorbsClaimEqualToBadDebt() public {
        _seed(10, 0);

        vm.expectEmit(address(perp));
        emit IPerp.LossSocialized(10, 10, 0);
        uint256 remaining = perp.socializeLoss(10);

        assertEq(remaining, 0, "claim that clears bad debt pays nothing");
        assertEq(perp.solvencyState().badDebt, 0, "bad debt fully retired");
    }

    function test_socializeLoss_NoBadDebtReturnsOriginalAmount() public {
        _seed(0, 100);

        uint256 remaining = perp.socializeLoss(60);

        assertEq(remaining, 60);
        assertEq(perp.solvencyState().badDebt, 0);
    }

    function test_socializeLoss_ZeroAmountReturnsZero() public {
        _seed(10, 100);
        vm.expectEmit(false, false, false, false, address(perp), 0);
        emit IPerp.LossSocialized(0, 0, 0);
        assertEq(perp.socializeLoss(0), 0);
        assertEq(perp.solvencyState().badDebt, 10);
    }

    // Helpers

    function _seed(uint128 badDebt, uint128 totalMargin) internal {
        perp.setSolvencyState(SolvencyState(badDebt, totalMargin));
    }
}
