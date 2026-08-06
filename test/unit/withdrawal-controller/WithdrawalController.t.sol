// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {WithdrawalController} from "../../../src/WithdrawalController.sol";
import {IWithdrawalController} from "../../../src/interfaces/IWithdrawalController.sol";
import {USDC} from "../../../src/libraries/Constants.sol";
import "../../../src/libraries/Errors.sol";
import {
    ClaimCreated,
    ClaimReduced,
    ClaimReleased,
    InstantPayout,
    RateLimitSet,
    ChallengeWindowSet
} from "../../../src/libraries/Events.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";

/// @dev Stands in for the PerpFactory's live role resolution.
contract MockRoles {
    address public controllerAdmin;
    address public controllerGuardian;

    constructor(address admin, address guardian) {
        controllerAdmin = admin;
        controllerGuardian = guardian;
    }
}

/// @dev Stands in for the Perp's recovery hook; records re-absorbed amounts.
contract MockPerpRecovery {
    uint256 public absorbed;

    function absorbRecovery(uint128 amount) external {
        absorbed += amount;
    }
}

/// @dev Exercises the controller in isolation: the "perp" is a mock whose address we prank, and USDC is
/// dealt directly to mirror the escrow pushes the real Perp performs on the queued path.
contract WithdrawalControllerTest is Test {
    using SafeTransferLib for address;

    uint128 internal constant CAPACITY = 100e6;
    uint128 internal constant REFILL = 1e6; // per second
    uint48 internal constant WINDOW = 1 days;
    uint256 internal constant TIMELOCK = 2 days;

    WithdrawalController internal controller;
    MockPerpRecovery internal perp;
    MockRoles internal roles;

    address internal ADMIN = makeAddr("ADMIN");
    address internal GUARDIAN = makeAddr("GUARDIAN");
    address internal RECIPIENT = makeAddr("RECIPIENT");

    function setUp() public {
        vm.warp(1_700_000_000);
        deployCodeTo("TestnetUSDC.sol", abi.encode(ADMIN), USDC);
        perp = new MockPerpRecovery();
        roles = new MockRoles(ADMIN, GUARDIAN);
        controller = new WithdrawalController();
        controller.initialize(address(perp), address(roles), CAPACITY, REFILL, WINDOW, TIMELOCK);
    }

    function requestAsPerp(address recipient, uint128 amount) internal returns (bool instant) {
        vm.prank(address(perp));
        instant = controller.requestPayout(recipient, amount);
        // mirror the Perp: escrow the full amount with the controller on the queued path
        if (!instant) deal(USDC, address(controller), USDC.balanceOf(address(controller)) + amount);
    }

    function rateLimit() internal view returns (IWithdrawalController.ExitRateLimit memory l) {
        (l.capacity, l.available, l.refillPerSecond, l.lastUpdated) = controller.rateLimit();
    }

    function claim(uint256 id) internal view returns (IWithdrawalController.Claim memory c) {
        (c.originalAmount, c.currentAmount, c.recipient, c.createdAt, c.status, c.paused) = controller.claims(id);
    }

    /* INITIALIZATION */

    function test_initialize_Reverts_AlreadyInitialized() public {
        vm.expectRevert(AlreadyInitialized.selector);
        controller.initialize(address(perp), address(roles), CAPACITY, REFILL, WINDOW, TIMELOCK);
    }

    function test_initialize_Reverts_ZeroAddress() public {
        WithdrawalController fresh = new WithdrawalController();
        vm.expectRevert(ZeroAddress.selector);
        fresh.initialize(address(0), address(roles), CAPACITY, REFILL, WINDOW, TIMELOCK);
    }

    /* TOKEN BUCKET */

    function test_requestPayout_InstantConsumesCapacity() public {
        assertTrue(requestAsPerp(RECIPIENT, 30e6));
        assertEq(rateLimit().available, CAPACITY - 30e6);
    }

    function test_requestPayout_Reverts_NotPerp() public {
        vm.expectRevert(NotPerp.selector);
        controller.requestPayout(RECIPIENT, 1e6);
    }

    function test_requestPayout_QueuesFullAmountWithoutPartialConsumption() public {
        assertTrue(requestAsPerp(RECIPIENT, 95e6));
        uint128 availableBefore = rateLimit().available;

        vm.expectEmit(address(controller));
        emit ClaimCreated(1, RECIPIENT, 20e6);
        assertFalse(requestAsPerp(RECIPIENT, 20e6));

        assertEq(rateLimit().available, availableBefore, "queued payout must not consume partial capacity");
        assertEq(claim(1).currentAmount, 20e6);
        assertEq(controller.totalReserved(), 20e6);
    }

    function test_refill_SaturatesAtCapacity() public {
        assertTrue(requestAsPerp(RECIPIENT, 90e6));
        skip(365 days);
        assertTrue(requestAsPerp(RECIPIENT, 1));
        assertEq(rateLimit().available, CAPACITY - 1, "arbitrary idle refills only to capacity");
    }

    function test_refill_AccruesLinearly() public {
        assertTrue(requestAsPerp(RECIPIENT, 90e6)); // available: 10e6
        skip(20); // +20e6
        assertTrue(requestAsPerp(RECIPIENT, 0));
        assertEq(rateLimit().available, 30e6);
    }

    function test_splitPayouts_CannotExceedCapacity() public {
        assertTrue(requestAsPerp(RECIPIENT, 30e6)); // 70 left
        assertTrue(requestAsPerp(RECIPIENT, 60e6)); // 10 left
        assertFalse(requestAsPerp(RECIPIENT, 20e6), "third payout must queue in full");
        assertFalse(requestAsPerp(makeAddr("OTHER"), 11e6), "different recipient creates no extra capacity");
    }

    function test_lowerCapacity_ClampsAvailable() public {
        vm.prank(GUARDIAN);
        controller.lowerCapacity(40e6);
        assertEq(rateLimit().capacity, 40e6);
        assertEq(rateLimit().available, 40e6, "available clamps to the new capacity immediately");
    }

    function test_disableInstant_QueuesEverything() public {
        vm.prank(GUARDIAN);
        controller.disableInstant();
        assertFalse(requestAsPerp(RECIPIENT, 1), "zero instant configuration routes every payout to escrow");
        skip(365 days);
        assertFalse(requestAsPerp(RECIPIENT, 1), "zero refill accrues nothing");
    }

    function test_guardianLowering_Reverts_AmountNotDecreased() public {
        vm.prank(GUARDIAN);
        vm.expectRevert(AmountNotDecreased.selector);
        controller.lowerCapacity(CAPACITY);
        vm.prank(GUARDIAN);
        vm.expectRevert(AmountNotDecreased.selector);
        controller.lowerRefill(REFILL);
    }

    function test_setRateLimit_RefreshesWithOldRateFirst() public {
        assertTrue(requestAsPerp(RECIPIENT, 90e6)); // available: 10e6, old refill 1e6/s

        vm.prank(ADMIN);
        controller.submit(abi.encodeCall(WithdrawalController.setRateLimit, (200e6, 0)));
        skip(TIMELOCK);
        controller.setRateLimit(200e6, 0);

        // 2 days elapsed at the OLD 1e6/s rate saturates at the old 100e6 cap... refill accrues up to the
        // old capacity, then the new capacity applies without retroactive refill at the new rate.
        assertEq(rateLimit().capacity, 200e6);
        assertEq(rateLimit().available, CAPACITY, "elapsed capacity accrued under the previous configuration");
        assertEq(rateLimit().refillPerSecond, 0);
    }

    /* CLAIM LIFECYCLE */

    function test_release_AfterWindow() public {
        vm.prank(GUARDIAN);
        controller.disableInstant();
        requestAsPerp(RECIPIENT, 50e6);

        skip(WINDOW);
        vm.expectEmit(address(controller));
        emit ClaimReleased(1, RECIPIENT, 50e6);
        controller.release(1);

        assertEq(USDC.balanceOf(RECIPIENT), 50e6);
        assertEq(controller.totalReserved(), 0);
        assertEq(uint8(claim(1).status), uint8(IWithdrawalController.ClaimStatus.Completed));
    }

    function test_release_Reverts_ClaimNotReady() public {
        vm.prank(GUARDIAN);
        controller.disableInstant();
        requestAsPerp(RECIPIENT, 50e6);

        skip(WINDOW - 1);
        vm.expectRevert(ClaimNotReady.selector);
        controller.release(1);
    }

    function test_release_Reverts_DoubleRelease() public {
        vm.prank(GUARDIAN);
        controller.disableInstant();
        requestAsPerp(RECIPIENT, 50e6);
        skip(WINDOW);
        controller.release(1);

        vm.expectRevert(ClaimNotPending.selector);
        controller.release(1);
    }

    function test_release_LargerThanBucketCapacity_DoesNotTouchBucket() public {
        requestAsPerp(RECIPIENT, 500e6); // exceeds bucket -> queued
        uint128 availableBefore = rateLimit().available;

        skip(WINDOW);
        controller.release(1);

        assertEq(USDC.balanceOf(RECIPIENT), 500e6, "queued claim releases in full regardless of bucket capacity");
        (, uint128 availableAfter,,) = controller.rateLimit();
        assertEq(availableAfter, availableBefore, "release consumes no bucket capacity");
    }

    function test_release_Reverts_ReleasesArePaused() public {
        vm.prank(GUARDIAN);
        controller.disableInstant();
        requestAsPerp(RECIPIENT, 50e6);
        skip(WINDOW);

        vm.prank(GUARDIAN);
        controller.pauseReleases();
        vm.expectRevert(ReleasesArePaused.selector);
        controller.release(1);

        vm.prank(GUARDIAN);
        controller.unpauseReleases();
        controller.release(1);
    }

    function test_release_Reverts_ClaimIsPaused() public {
        vm.prank(GUARDIAN);
        controller.disableInstant();
        requestAsPerp(RECIPIENT, 50e6);
        skip(WINDOW);

        vm.prank(GUARDIAN);
        controller.pauseClaim(1);
        vm.expectRevert(ClaimIsPaused.selector);
        controller.release(1);
    }

    /* GUARDIAN CLAIM ADJUSTMENT */

    function test_reduceClaim_RecoversToPerp() public {
        vm.prank(GUARDIAN);
        controller.disableInstant();
        requestAsPerp(RECIPIENT, 50e6);

        vm.prank(GUARDIAN);
        controller.pauseClaim(1);
        vm.prank(GUARDIAN);
        vm.expectEmit(address(controller));
        emit ClaimReduced(1, 50e6, 20e6, bytes32("evidence"), GUARDIAN);
        controller.reduceClaim(1, 20e6, bytes32("evidence"));

        assertEq(claim(1).currentAmount, 20e6);
        assertEq(claim(1).originalAmount, 50e6);
        assertEq(controller.totalReserved(), 20e6);
        assertEq(USDC.balanceOf(address(perp)), 30e6, "removed amount returned to the market");
        assertEq(perp.absorbed(), 30e6, "recovery hook invoked with the removed amount");

        vm.prank(GUARDIAN);
        controller.unpauseClaim(1);
        skip(WINDOW);
        controller.release(1);
        assertEq(USDC.balanceOf(RECIPIENT), 20e6, "claim releases only the adjusted entitlement");
    }

    function test_reduceClaim_ToZeroCancels() public {
        vm.prank(GUARDIAN);
        controller.disableInstant();
        requestAsPerp(RECIPIENT, 50e6);

        vm.startPrank(GUARDIAN);
        controller.pauseClaim(1);
        controller.reduceClaim(1, 0, bytes32(0));
        vm.stopPrank();

        assertEq(uint8(claim(1).status), uint8(IWithdrawalController.ClaimStatus.Cancelled));
        skip(WINDOW);
        vm.expectRevert(ClaimNotPending.selector);
        controller.release(1);
    }

    function test_reduceClaim_Reverts_ClaimNotPaused() public {
        vm.prank(GUARDIAN);
        controller.disableInstant();
        requestAsPerp(RECIPIENT, 50e6);

        vm.prank(GUARDIAN);
        vm.expectRevert(ClaimNotPaused.selector);
        controller.reduceClaim(1, 20e6, bytes32(0));
    }

    function test_reduceClaim_Reverts_NotGuardian() public {
        vm.prank(GUARDIAN);
        controller.disableInstant();
        requestAsPerp(RECIPIENT, 50e6);
        vm.prank(GUARDIAN);
        controller.pauseClaim(1);

        vm.prank(ADMIN); // even the admin cannot adjust claims
        vm.expectRevert(NotGuardian.selector);
        controller.reduceClaim(1, 20e6, bytes32(0));
    }

    function test_reduceClaim_Reverts_AmountNotDecreased() public {
        vm.prank(GUARDIAN);
        controller.disableInstant();
        requestAsPerp(RECIPIENT, 50e6);
        vm.prank(GUARDIAN);
        controller.pauseClaim(1);

        vm.prank(GUARDIAN);
        vm.expectRevert(AmountNotDecreased.selector);
        controller.reduceClaim(1, 50e6, bytes32(0)); // equal is not a decrease
    }

    /* CHALLENGE WINDOW */

    function test_increaseChallengeWindow_RetroactiveToPendingClaims() public {
        vm.prank(GUARDIAN);
        controller.disableInstant();
        requestAsPerp(RECIPIENT, 50e6);

        skip(WINDOW - 1 hours); // almost mature
        vm.prank(GUARDIAN);
        controller.increaseChallengeWindow(WINDOW + 7 days);

        skip(2 hours); // would have matured under the old window
        vm.expectRevert(ClaimNotReady.selector);
        controller.release(1);

        skip(7 days);
        controller.release(1);
    }

    function test_setChallengeWindow_ReductionRequiresTimelock() public {
        vm.expectRevert(DataNotTimelocked.selector);
        controller.setChallengeWindow(1 hours);

        vm.prank(ADMIN);
        controller.submit(abi.encodeCall(WithdrawalController.setChallengeWindow, (uint48(1 hours))));
        vm.expectRevert(TimelockNotExpired.selector);
        controller.setChallengeWindow(1 hours);

        skip(TIMELOCK);
        controller.setChallengeWindow(1 hours);
        assertEq(controller.challengeWindow(), 1 hours);
    }

    function test_increaseChallengeWindow_Reverts_WindowNotIncreased() public {
        vm.prank(GUARDIAN);
        vm.expectRevert(WindowNotIncreased.selector);
        controller.increaseChallengeWindow(WINDOW);
    }

    /* ROLES & TIMELOCK */

    function test_guardianFunctions_Revert_NotGuardian() public {
        vm.expectRevert(NotGuardian.selector);
        controller.pauseReleases();
        vm.expectRevert(NotGuardian.selector);
        controller.lowerCapacity(1);
        vm.expectRevert(NotGuardian.selector);
        controller.disableInstant();
        vm.expectRevert(NotGuardian.selector);
        controller.increaseChallengeWindow(WINDOW + 1);
    }

    function test_submit_Reverts_NotControllerAdmin() public {
        vm.prank(GUARDIAN); // guardian cannot loosen
        vm.expectRevert(NotControllerAdmin.selector);
        controller.submit(abi.encodeCall(WithdrawalController.setRateLimit, (200e6, REFILL)));
    }

    function test_roleRotation_ResolvesLive() public {
        address newGuardian = makeAddr("NEW_GUARDIAN");
        MockRoles(address(roles)); // silence linters
        vm.store(address(roles), bytes32(uint256(1)), bytes32(uint256(uint160(newGuardian))));

        vm.prank(GUARDIAN);
        vm.expectRevert(NotGuardian.selector);
        controller.pauseReleases();
        vm.prank(newGuardian);
        controller.pauseReleases();
    }
}
