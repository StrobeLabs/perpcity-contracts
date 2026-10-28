// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { toBalanceDelta } from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import { Test } from "forge-std/Test.sol";
import { PerpLogic } from "src/libraries/PerpLogic.sol";

/// @dev Entries are 10 perps for 500 quote, so the average entry is 50.
contract LockedInLossTest is Test {
    // Happy paths

    function test_lockedInLoss_OnlyBelowTheEntry() public pure {
        assertEq(PerpLogic.lockedInLoss(toBalanceDelta(10, -500), toBalanceDelta(7, -353), 100), -3, "long sold at 49");
        assertEq(PerpLogic.lockedInLoss(toBalanceDelta(10, -500), toBalanceDelta(7, -347), 100), 0, "long sold at 51");
        assertEq(
            PerpLogic.lockedInLoss(toBalanceDelta(-10, 500), toBalanceDelta(-7, 347), 100), -3, "short bought at 51"
        );
        assertEq(
            PerpLogic.lockedInLoss(toBalanceDelta(-10, 500), toBalanceDelta(-7, 353), 100), 0, "short bought at 49"
        );
    }

    function test_lockedInLoss_CappedAtMargin() public pure {
        assertEq(PerpLogic.lockedInLoss(toBalanceDelta(10, -500), toBalanceDelta(7, -353), 2), -2, "capped");
        assertEq(PerpLogic.lockedInLoss(toBalanceDelta(10, -500), toBalanceDelta(7, -353), 0), 0, "zero margin");
        assertEq(PerpLogic.lockedInLoss(toBalanceDelta(10, -500), toBalanceDelta(7, -353), -1), 0, "negative margin");
    }

    /// @dev One of 3 perps entered for 10 closes at 3 (long) or 4 (short): a third of a unit, rounded to a full unit
    /// against the position.
    function test_lockedInLoss_RoundsAgainstThePosition() public pure {
        assertEq(PerpLogic.lockedInLoss(toBalanceDelta(3, -10), toBalanceDelta(2, -7), 100), -1, "long");
        assertEq(PerpLogic.lockedInLoss(toBalanceDelta(-3, 10), toBalanceDelta(-2, 6), 100), -1, "short");
    }
}
