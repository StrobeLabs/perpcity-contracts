// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {EchidnaTester} from "../../invariant/EchidnaTester.sol";

contract BadDebtHelpersTest is EchidnaTester {
    function test_createBadDebtScenario_liquidatesMaker() public {
        uint256 makerId = perp.nextPosId();
        this.createBadDebtScenario(0, 1);
        assert(perp.nextPosId() == makerId + 3);
        assert(perp.makerDetails(makerId).liquidity == 0);
        assert(!unexpectedRevert);
    }

    function test_createBadDebtViaBackstop_transfersOwner() public {
        uint256 makerId = perp.nextPosId();
        this.createBadDebtViaBackstop(0, 2, 3);
        uint256 takerId = makerId + 2;
        assert(perp.nextPosId() == makerId + 3);
        assert(perp.positionOwner(takerId) == actors.pick(3));
        assert(!unexpectedRevert);
    }
}
