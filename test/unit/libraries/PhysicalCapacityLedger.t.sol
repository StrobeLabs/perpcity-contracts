// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerp} from "src/interfaces/IPerp.sol";
import {Test, stdError} from "forge-std/Test.sol";
import {PerpLogic} from "src/libraries/PerpLogic.sol";
import {PerpAmmLogic} from "src/libraries/PerpAmmLogic.sol";
import {PerpStorage, PhysicalCapacity} from "src/libraries/Structs.sol";
import {Errors} from "src/libraries/Errors.sol";

/// @dev Minimal harness exposing the internal physical-ledger mutators over a controllable `PerpStorage`, so
/// the directional coverage guards, removal clamp, and whole-atom coverage check
/// can be driven at their numeric boundaries without standing up a market (a live pool cannot fill a swap
/// the ledger does not already cover, so the guards are unreachable end-to-end except through rounding dust).
contract PhysicalCapacityLedgerHarness {
    PerpStorage internal s;

    function seed(uint256 longCloseX64, uint256 shortCloseX64, uint128 oiLong, uint128 oiShort) external {
        s.physicalCap = PhysicalCapacity(longCloseX64, shortCloseX64);
        s.oi.long = oiLong;
        s.oi.short = oiShort;
        // These numeric ledger tests model a pool that still has maker liquidity after a debit.
        s.fundingState.makerLiquidity = 1;
    }

    function rotate(int256 perpDelta, int256 filledPerpDelta) external {
        PerpAmmLogic.rotatePhysicalCapacity(s, perpDelta, filledPerpDelta);
    }

    function update(uint256 longX64, uint256 shortX64, bool add) external {
        PerpLogic.updatePhysicalCapacity(s, longX64, shortX64, add);
    }

    function physicalCap() external view returns (PhysicalCapacity memory) {
        return s.physicalCap;
    }
}

/// @dev Maker opens, adjustments, moves and liquidations update the ledger; taker swaps rotate it.
/// This suite owns crosswise arithmetic, rounding and directional guards; entry points assert their own deltas.
contract PhysicalCapacityLedgerTest is Test {
    uint256 internal constant ONE = 1 << 64;

    PhysicalCapacityLedgerHarness internal harness;

    function setUp() public {
        harness = new PhysicalCapacityLedgerHarness();
    }

    // Reverts

    function test_rotate_Reverts_Buy_ShortCloseCapacityExceeded() public {
        harness.seed(0, 5 * ONE, 0, 0);
        vm.expectRevert(Errors.ShortCloseCapacityExceeded.selector);
        harness.rotate(6, 6);
    }

    function test_rotate_Reverts_Sell_LongCloseCapacityExceeded() public {
        harness.seed(5 * ONE, 0, 0, 0);
        vm.expectRevert(Errors.LongCloseCapacityExceeded.selector);
        harness.rotate(-6, -6);
    }

    function test_update_Reverts_RemoveClampViolatesLongCoverage() public {
        harness.seed(3 * ONE, 7 * ONE, 1, 0);
        vm.expectRevert(Errors.LongCloseCapacityExceeded.selector);
        harness.update(0, 10 * ONE, false);
    }

    function test_update_Reverts_RemoveClampViolatesShortCoverage() public {
        harness.seed(3 * ONE, 7 * ONE, 0, 1);
        vm.expectRevert(Errors.ShortCloseCapacityExceeded.selector);
        harness.update(10 * ONE, 0, false);
    }

    function test_update_Add_Overflow_Reverts() public {
        harness.seed(type(uint256).max, 0, 0, 0);
        vm.expectRevert(stdError.arithmeticError);
        harness.update(0, 1, true);
    }

    // Happy paths

    function test_coverageCheck_FloorsToWholeAtoms() public {
        // OI equal to the floored ledger passes; sub-atom remainder never rounds coverage up
        harness.seed(4 * ONE + (ONE - 1), 4 * ONE + (ONE - 1), 4, 4);
        harness.update(0, 0, true);

        harness.seed(4 * ONE + (ONE - 1), 4 * ONE + (ONE - 1), 5, 4);
        vm.expectRevert(Errors.LongCloseCapacityExceeded.selector);
        harness.update(0, 0, true);

        harness.seed(4 * ONE + (ONE - 1), 4 * ONE + (ONE - 1), 4, 5);
        vm.expectRevert(Errors.ShortCloseCapacityExceeded.selector);
        harness.update(0, 0, true);
    }

    function test_rotate_ExactBoundary_DrainsSideToZero() public {
        harness.seed(ONE, 5 * ONE, 0, 0);
        vm.expectEmit(address(harness));
        emit IPerp.PhysicalCapacityUpdated(PhysicalCapacity(6 * ONE, 0));
        harness.rotate(5, 5);

        PhysicalCapacity memory phys = harness.physicalCap();
        assertEq(phys.longCloseX64, 6 * ONE);
        assertEq(phys.shortCloseX64, 0);
    }

    function test_rotate_Buy_Shortfall_DebitsRequestedCreditsFilled() public {
        harness.seed(0, 5 * ONE, 0, 0);
        vm.expectEmit(address(harness));
        emit IPerp.PhysicalCapacityUpdated(PhysicalCapacity(3 * ONE, 0));
        harness.rotate(5, 3);

        PhysicalCapacity memory phys = harness.physicalCap();
        assertEq(phys.shortCloseX64, 0, "the written-off remainder leaves short-close depth too");
        assertEq(phys.longCloseX64, 3 * ONE, "only the fill creates long-close room");
    }

    function test_update_Add_MapsCrosswise() public {
        harness.seed(10 * ONE, 20 * ONE, 0, 0);
        // longX64 is perp held above the price, shortX64 is room below it
        vm.expectEmit(address(harness));
        emit IPerp.PhysicalCapacityUpdated(PhysicalCapacity(13 * ONE, 22 * ONE));
        harness.update(2 * ONE, 3 * ONE, true);

        PhysicalCapacity memory phys = harness.physicalCap();
        assertEq(phys.longCloseX64, 13 * ONE, "below-price room backs long closes");
        assertEq(phys.shortCloseX64, 22 * ONE, "above-price perp backs short closes");
    }

    function test_update_Remove_ExactDebitIncludingRemainders() public {
        harness.seed(3 * ONE + 5, 7 * ONE + 9, 0, 0);
        vm.expectEmit(address(harness));
        emit IPerp.PhysicalCapacityUpdated(PhysicalCapacity(0, 0));
        harness.update(7 * ONE + 9, 3 * ONE + 5, false);

        PhysicalCapacity memory phys = harness.physicalCap();
        assertEq(phys.longCloseX64, 0);
        assertEq(phys.shortCloseX64, 0);
    }

    function test_update_Remove_ClampsAtZeroInsteadOfReverting() public {
        harness.seed(3 * ONE, 7 * ONE, 0, 0);
        // a live re-evaluation above the tracked ledger (pool rounding dust) clamps rather than underflowing
        vm.expectEmit(address(harness));
        emit IPerp.PhysicalCapacityUpdated(PhysicalCapacity(0, 0));
        harness.update(10 * ONE, 10 * ONE, false);

        PhysicalCapacity memory phys = harness.physicalCap();
        assertEq(phys.longCloseX64, 0);
        assertEq(phys.shortCloseX64, 0);
    }

    function test_rotate_Sell_CreditsShortCloseCapacity() public {
        harness.seed(10 * ONE, 20 * ONE, 0, 0);
        vm.expectEmit(address(harness));
        emit IPerp.PhysicalCapacityUpdated(PhysicalCapacity(7 * ONE, 23 * ONE));
        harness.rotate(-3, -3);
        assertEq(abi.encode(harness.physicalCap()), abi.encode(PhysicalCapacity(7 * ONE, 23 * ONE)));
    }
}
