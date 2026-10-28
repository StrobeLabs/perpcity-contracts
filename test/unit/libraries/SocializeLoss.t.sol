// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { Test } from "forge-std/Test.sol";
import { IPerp } from "src/interfaces/IPerp.sol";
import { Errors } from "src/libraries/Errors.sol";
import { PerpAmmLogic } from "src/libraries/PerpAmmLogic.sol";
import { SolvencyState } from "src/libraries/Structs.sol";

contract SocializeLossHarness {
    SolvencyState internal s;

    function seed(uint128 badDebt_, uint128 totalMargin_) external {
        s.badDebt = badDebt_;
        s.totalMargin = totalMargin_;
    }

    function badDebt() external view returns (uint128) {
        return s.badDebt;
    }

    function socializeLoss(uint256 originalAmt) external returns (uint256) {
        return PerpAmmLogic.socializeLoss(s, originalAmt);
    }
}

/// @dev Payouts through transferMargin and swap-fee accrual socialize claims against bad debt.
/// This suite owns the haircut branches; entry-point suites assert their own resulting claims and events.
contract SocializeLossTest is Test {
    SocializeLossHarness internal harness;

    function setUp() public {
        harness = new SocializeLossHarness();
    }

    // Reverts

    function test_socializeLoss_Reverts_NoSystemFunds() public {
        harness.seed(10, 0); // a claim above the bad debt at zero margin

        vm.expectRevert(Errors.NoSystemFunds.selector);
        harness.socializeLoss(11);
    }

    // Happy paths

    function test_socializeLoss_UsesBadDebtAndTotalMarginClaimBase() public {
        harness.seed(20, 100);

        vm.expectEmit(address(harness));
        emit IPerp.LossSocialized(60, 10, 10);
        uint256 remaining = harness.socializeLoss(60);

        assertEq(remaining, 50, "60 claim should receive 50 with 20 / 120 haircut");
        assertEq(harness.badDebt(), 10, "haircut reduces bad debt by fee charged");
    }

    function test_socializeLoss_ChargesAtMostOutstandingBadDebt() public {
        harness.seed(10, 1);

        vm.expectEmit(address(harness));
        emit IPerp.LossSocialized(100, 10, 0);
        uint256 remaining = harness.socializeLoss(100);

        assertEq(remaining, 90, "fee capped at outstanding bad debt");
        assertEq(harness.badDebt(), 0, "bad debt fully socialized");
    }

    function test_socializeLoss_ZeroMarginAbsorbsClaimWithinBadDebt() public {
        harness.seed(10, 0);

        vm.expectEmit(address(harness));
        emit IPerp.LossSocialized(4, 4, 6);
        uint256 remaining = harness.socializeLoss(4);

        assertEq(remaining, 0, "fully impaired claim pays nothing");
        assertEq(harness.badDebt(), 6, "claim retires bad debt one for one");
    }

    function test_socializeLoss_ZeroMarginAbsorbsClaimEqualToBadDebt() public {
        harness.seed(10, 0);

        vm.expectEmit(address(harness));
        emit IPerp.LossSocialized(10, 10, 0);
        uint256 remaining = harness.socializeLoss(10);

        assertEq(remaining, 0, "claim that clears bad debt pays nothing");
        assertEq(harness.badDebt(), 0, "bad debt fully retired");
    }

    function test_socializeLoss_NoBadDebtReturnsOriginalAmount() public {
        harness.seed(0, 100);

        uint256 remaining = harness.socializeLoss(60);

        assertEq(remaining, 60);
        assertEq(harness.badDebt(), 0);
    }

    function test_socializeLoss_ZeroAmountReturnsZero() public {
        harness.seed(10, 100);
        vm.expectEmit(false, false, false, false, address(harness), 0);
        emit IPerp.LossSocialized(0, 0, 0);
        assertEq(harness.socializeLoss(0), 0);
        assertEq(harness.badDebt(), 10);
    }
}
