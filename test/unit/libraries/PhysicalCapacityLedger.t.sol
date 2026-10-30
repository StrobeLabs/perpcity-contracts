// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { IPerp } from "src/interfaces/IPerp.sol";
import { Errors } from "src/libraries/Errors.sol";
import { PhysicalCapacity, FundingState, OpenInterest } from "src/libraries/Structs.sol";

import { Base } from "../../Base.sol";

/// @dev Maker opens, adjustments, moves and liquidations update the ledger; taker swaps rotate it.
/// This suite owns crosswise arithmetic, rounding and directional guards; entry points assert their own deltas.
contract PhysicalCapacityLedgerTest is Base {
    uint256 internal constant ONE = 1 << 64;

    // Reverts

    function test_rotate_Reverts_Buy_ShortCloseCapacityExceeded() public {
        _seed(0, 5 * ONE, 0, 0);
        vm.expectRevert(Errors.ShortCloseCapacityExceeded.selector);
        perp.rotatePhysicalCapacity(6, 6);
    }

    function test_rotate_Reverts_Sell_LongCloseCapacityExceeded() public {
        _seed(5 * ONE, 0, 0, 0);
        vm.expectRevert(Errors.LongCloseCapacityExceeded.selector);
        perp.rotatePhysicalCapacity(-6, -6);
    }

    function test_update_Reverts_RemoveClampViolatesLongCoverage() public {
        _seed(3 * ONE, 7 * ONE, 1, 0);
        vm.expectRevert(Errors.LongCloseCapacityExceeded.selector);
        perp.updatePhysicalCapacity(0, 10 * ONE, false);
    }

    function test_update_Reverts_RemoveClampViolatesShortCoverage() public {
        _seed(3 * ONE, 7 * ONE, 0, 1);
        vm.expectRevert(Errors.ShortCloseCapacityExceeded.selector);
        perp.updatePhysicalCapacity(10 * ONE, 0, false);
    }

    // Happy paths

    function test_coverageCheck_FloorsToWholeAtoms() public {
        // OI equal to the floored ledger passes; sub-atom remainder never rounds coverage up
        _seed(4 * ONE + (ONE - 1), 4 * ONE + (ONE - 1), 4, 4);
        perp.updatePhysicalCapacity(0, 0, true);

        _seed(4 * ONE + (ONE - 1), 4 * ONE + (ONE - 1), 5, 4);
        vm.expectRevert(Errors.LongCloseCapacityExceeded.selector);
        perp.updatePhysicalCapacity(0, 0, true);

        _seed(4 * ONE + (ONE - 1), 4 * ONE + (ONE - 1), 4, 5);
        vm.expectRevert(Errors.ShortCloseCapacityExceeded.selector);
        perp.updatePhysicalCapacity(0, 0, true);
    }

    function test_rotate_ExactBoundary_DrainsSideToZero() public {
        _seed(ONE, 5 * ONE, 0, 0);
        vm.expectEmit(address(perp));
        emit IPerp.PhysicalCapacityUpdated(PhysicalCapacity(6 * ONE, 0));
        perp.rotatePhysicalCapacity(5, 5);

        PhysicalCapacity memory phys = perp.rawPhysicalCapacity();
        assertEq(phys, PhysicalCapacity(6 * ONE, 0));
    }

    function test_rotate_Buy_Shortfall_DebitsRequestedCreditsFilled() public {
        _seed(0, 5 * ONE, 0, 0);
        vm.expectEmit(address(perp));
        emit IPerp.PhysicalCapacityUpdated(PhysicalCapacity(3 * ONE, 0));
        perp.rotatePhysicalCapacity(5, 3);

        PhysicalCapacity memory phys = perp.rawPhysicalCapacity();
        assertEq(phys, PhysicalCapacity(3 * ONE, 0));
    }

    function test_update_Add_MapsCrosswise() public {
        _seed(10 * ONE, 20 * ONE, 0, 0);
        // longX64 is perp held above the price, shortX64 is room below it
        vm.expectEmit(address(perp));
        emit IPerp.PhysicalCapacityUpdated(PhysicalCapacity(13 * ONE, 22 * ONE));
        perp.updatePhysicalCapacity(2 * ONE, 3 * ONE, true);

        PhysicalCapacity memory phys = perp.rawPhysicalCapacity();
        assertEq(phys, PhysicalCapacity(13 * ONE, 22 * ONE));
    }

    function test_update_Remove_ExactDebitIncludingRemainders() public {
        _seed(3 * ONE + 5, 7 * ONE + 9, 0, 0);
        vm.expectEmit(address(perp));
        emit IPerp.PhysicalCapacityUpdated(PhysicalCapacity(0, 0));
        perp.updatePhysicalCapacity(7 * ONE + 9, 3 * ONE + 5, false);

        PhysicalCapacity memory phys = perp.rawPhysicalCapacity();
        assertEq(phys, PhysicalCapacity(0, 0));
    }

    function test_update_Remove_ClampsAtZeroInsteadOfReverting() public {
        _seed(3 * ONE, 7 * ONE, 0, 0);
        // a live re-evaluation above the tracked ledger (pool rounding dust) clamps rather than underflowing
        vm.expectEmit(address(perp));
        emit IPerp.PhysicalCapacityUpdated(PhysicalCapacity(0, 0));
        perp.updatePhysicalCapacity(10 * ONE, 10 * ONE, false);

        PhysicalCapacity memory phys = perp.rawPhysicalCapacity();
        assertEq(phys, PhysicalCapacity(0, 0));
    }

    function test_rotate_Sell_CreditsShortCloseCapacity() public {
        _seed(10 * ONE, 20 * ONE, 0, 0);
        vm.expectEmit(address(perp));
        emit IPerp.PhysicalCapacityUpdated(PhysicalCapacity(7 * ONE, 23 * ONE));
        perp.rotatePhysicalCapacity(-3, -3);
        assertEq(perp.rawPhysicalCapacity(), PhysicalCapacity(7 * ONE, 23 * ONE));
    }

    // Helpers

    /// @dev Models a pool that still has maker liquidity after a debit.
    function _seed(uint256 longCloseX64, uint256 shortCloseX64, uint128 oiLong, uint128 oiShort) internal {
        perp.setRawPhysicalCapacity(PhysicalCapacity(longCloseX64, shortCloseX64));
        perp.setOpenInterest(OpenInterest(oiLong, oiShort));
        perp.setFundingState(FundingState(0, 0, 1));
    }
}
