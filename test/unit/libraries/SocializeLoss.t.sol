// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {PerpAmmLogic} from "src/libraries/PerpAmmLogic.sol";
import {SolvencyState} from "src/libraries/Structs.sol";
import {Errors} from "src/libraries/Errors.sol";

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

contract SocializeLossTest is Test {
    SocializeLossHarness internal harness;

    function setUp() public {
        harness = new SocializeLossHarness();
    }

    function test_socializeLoss_Reverts_WhenClaimExceedsBadDebtAtZeroMargin() public {
        harness.seed(10, 0);

        vm.expectRevert(Errors.NoSystemFunds.selector);
        harness.socializeLoss(11);
    }

    function test_socializeLoss_UsesBadDebtAndTotalMarginClaimBase() public {
        harness.seed(20, 100);

        uint256 remaining = harness.socializeLoss(60);

        assertEq(remaining, 50, "60 claim should receive 50 with 20 / 120 haircut");
        assertEq(harness.badDebt(), 10, "haircut reduces bad debt by fee charged");
    }

    function test_socializeLoss_ChargesAtMostOutstandingBadDebt() public {
        harness.seed(10, 1);

        uint256 remaining = harness.socializeLoss(100);

        assertEq(remaining, 90, "fee capped at outstanding bad debt");
        assertEq(harness.badDebt(), 0, "bad debt fully socialized");
    }

    function test_socializeLoss_ZeroMarginAbsorbsClaimWithinBadDebt() public {
        harness.seed(10, 0);

        uint256 remaining = harness.socializeLoss(4);

        assertEq(remaining, 0, "fully impaired claim pays nothing");
        assertEq(harness.badDebt(), 6, "claim retires bad debt one for one");
    }

    function test_socializeLoss_ZeroMarginAbsorbsClaimEqualToBadDebt() public {
        harness.seed(10, 0);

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
}
