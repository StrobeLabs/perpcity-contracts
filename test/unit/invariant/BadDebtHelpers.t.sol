// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {EchidnaTester} from "../../invariant/EchidnaTester.sol";
import {StdAssertions} from "forge-std/StdAssertions.sol";

contract BadDebtHelpersTest is EchidnaTester, StdAssertions {
    function test_createBadDebtScenario_booksBadDebt() public {
        uint256 makerId = perp.nextPosId();
        createBadDebtScenario(0, 1);
        uint256 takerId = makerId + 2;
        assertEq(perp.nextPosId(), makerId + 3);
        assertEq(perp.positionOwner(takerId), address(0));
        assertGt(perp.solvencyState().badDebt, 0);
        assertFalse(unexpectedRevert);
    }
}
