// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {EchidnaTester} from "../../invariant/EchidnaTester.sol";
import {StdAssertions} from "forge-std/StdAssertions.sol";

contract BadDebtHelpersTest is EchidnaTester, StdAssertions {
    function test_createBadDebtScenario_liquidatesMaker() public {
        uint256 makerId = perp.nextPosId();
        createBadDebtScenario(0, 1);
        assertEq(perp.nextPosId(), makerId + 3);
        assertEq(perp.makerDetails(makerId).liquidity, 0);
        assertFalse(unexpectedRevert);
    }

    function test_createBadDebtViaBackstop_transfersOwner() public {
        uint256 makerId = perp.nextPosId();
        createBadDebtViaBackstop(0, 2, 3);
        uint256 takerId = makerId + 2;
        assertEq(perp.nextPosId(), makerId + 3);
        assertEq(perp.positionOwner(takerId), actors.pick(3));
        assertFalse(unexpectedRevert);
    }
}
