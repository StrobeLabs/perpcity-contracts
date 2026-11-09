// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { SafeCastLib } from "solady/src/utils/SafeCastLib.sol";
import { SafeTransferLib } from "solady/src/utils/SafeTransferLib.sol";
import { IWithdrawalController } from "src/interfaces/IWithdrawalController.sol";
import { USDC } from "src/libraries/Constants.sol";
import { Errors } from "src/libraries/Errors.sol";
import { Claim, ClaimStatus, ExitRateLimit, WithdrawalConfig } from "src/libraries/Structs.sol";
import { WithdrawalController } from "src/WithdrawalController.sol";
import { Base } from "./../../Base.sol";

/// @dev Exercises the default market's controller in isolation: the governor sets its rate limit, the tests prank
/// the market's address, and USDC is dealt directly to mirror the escrow pushes the real Perp performs on the
/// queued path.
contract WithdrawalControllerTest is Base {
    using SafeCastLib for *;
    using SafeTransferLib for address;

    uint128 internal constant CAPACITY = 100e6;
    uint128 internal constant REFILL = 1e6; // per second

    // the payout the claim tests queue, and the amount the guardian reduces it to
    uint128 internal constant CLAIM_AMOUNT = 50e6;
    uint128 internal constant REDUCED_AMOUNT = 20e6;

    function setUp() public override {
        vm.warp(START_TIMESTAMP);
        super.setUp();
        vm.prank(address(governor));
        controller.setRateLimit(CAPACITY, REFILL);
    }

    // Reverts

    function test_initialize_Reverts_AlreadyInitialized() public {
        vm.expectRevert(Errors.AlreadyInitialized.selector);
        vm.prank(users.attacker);
        controller.initialize(address(perp), openWithdrawalConfig());
    }

    function test_initialize_Reverts_ZeroAddress() public {
        WithdrawalController fresh = new WithdrawalController();
        vm.expectRevert(Errors.ZeroAddress.selector);
        vm.prank(address(perpFactory));
        fresh.initialize(address(0), openWithdrawalConfig());
    }

    function test_initialize_Reverts_ZeroWindow() public {
        WithdrawalController fresh = new WithdrawalController();
        WithdrawalConfig memory config = openWithdrawalConfig();
        config.challengeWindow = 0;
        vm.expectRevert(Errors.ZeroWindow.selector);
        vm.prank(address(perpFactory));
        fresh.initialize(address(perp), config);
    }

    function test_requestPayout_Reverts_ZeroRecipient() public {
        vm.prank(address(perp));
        vm.expectRevert(Errors.ZeroAddress.selector);
        controller.requestPayout(address(0), 1e6);
    }

    function test_requestPayout_Reverts_NotPerp() public {
        vm.expectRevert(Errors.NotPerp.selector);
        vm.prank(users.attacker);
        controller.requestPayout(users.taker1, 1e6);
    }

    /// @dev Tightening may hold either value steady, but never raise one - that is the timelocked path.
    function test_lowerRateLimit_Reverts_AmountNotDecreased() public {
        vm.prank(users.perpOwner);
        vm.expectRevert(Errors.AmountNotDecreased.selector);
        controller.lowerRateLimit(CAPACITY + 1, REFILL);

        vm.prank(users.perpOwner);
        vm.expectRevert(Errors.AmountNotDecreased.selector);
        controller.lowerRateLimit(CAPACITY, REFILL + 1);

        vm.prank(users.perpOwner);
        controller.lowerRateLimit(CAPACITY, REFILL); // holding both steady is a no-op tighten
    }

    function test_lowerRateLimit_Reverts_NotGuardian() public {
        vm.expectRevert(Errors.NotGuardian.selector);
        vm.prank(users.attacker);
        controller.lowerRateLimit(0, 0);
    }

    function test_setRateLimit_Reverts_NotGovernor() public {
        vm.expectRevert(Errors.NotGovernor.selector);
        vm.prank(users.attacker);
        controller.setRateLimit(200e6, REFILL);
    }

    function test_release_Reverts_ClaimNotReady() public {
        _queueAllPayouts();
        _requestAsPerp(users.taker1, CLAIM_AMOUNT);

        skip(CHALLENGE_WINDOW - 1);
        vm.expectRevert(Errors.ClaimNotReady.selector);
        vm.prank(users.taker1);
        controller.release(1);
    }

    function test_release_Reverts_DoubleRelease() public {
        _queueAllPayouts();
        _requestAsPerp(users.taker1, CLAIM_AMOUNT);
        skip(CHALLENGE_WINDOW);
        vm.prank(users.taker1);
        controller.release(1);

        vm.expectRevert(Errors.ClaimNotPending.selector);
        vm.prank(users.taker1);
        controller.release(1);
    }

    function test_release_Reverts_ReleasesArePaused() public {
        _queueAllPayouts();
        _requestAsPerp(users.taker1, CLAIM_AMOUNT);
        skip(CHALLENGE_WINDOW);

        vm.prank(users.perpOwner);
        controller.pauseReleases();
        vm.expectRevert(Errors.ReleasesArePaused.selector);
        vm.prank(users.taker1);
        controller.release(1);

        vm.prank(address(governor));
        controller.unpauseReleases();
        vm.prank(users.taker1);
        controller.release(1);
    }

    function test_release_Reverts_ClaimIsPaused() public {
        _queueAllPayouts();
        _requestAsPerp(users.taker1, CLAIM_AMOUNT);
        skip(CHALLENGE_WINDOW);

        vm.prank(users.perpOwner);
        controller.pauseClaim(1);
        vm.expectRevert(Errors.ClaimIsPaused.selector);
        vm.prank(users.taker1);
        controller.release(1);

        Claim memory expected = _claim(1);
        vm.prank(users.perpOwner);
        controller.pauseReleases();
        vm.prank(address(governor));
        controller.unpauseReleases();
        assertFalse(controller.releasesPaused());
        assertEq(_claim(1), expected);
        vm.expectRevert(Errors.ClaimIsPaused.selector);
        vm.prank(users.taker1);
        controller.release(1);

        vm.prank(address(governor));
        controller.unpauseClaim(1);
        uint256 recipientBefore = USDC.balanceOf(users.taker1);
        uint256 controllerBefore = USDC.balanceOf(address(controller));
        vm.prank(users.taker1);
        controller.release(1);
        expected.paused = false;
        expected.status = ClaimStatus.Completed;
        assertEq(_claim(1), expected);
        assertEq(USDC.balanceOf(users.taker1), recipientBefore + CLAIM_AMOUNT);
        assertEq(USDC.balanceOf(address(controller)), controllerBefore - CLAIM_AMOUNT);
        assertEq(controller.totalReserved(), 0);
    }

    function test_reduceClaim_Reverts_ClaimNotPaused() public {
        _queueAllPayouts();
        _requestAsPerp(users.taker1, CLAIM_AMOUNT);

        vm.prank(users.perpOwner);
        vm.expectRevert(Errors.ClaimNotPaused.selector);
        controller.reduceClaim(1, REDUCED_AMOUNT, bytes32(0));
    }

    function test_reduceClaim_Reverts_NotGuardian() public {
        _queueAllPayouts();
        _requestAsPerp(users.taker1, CLAIM_AMOUNT);
        vm.prank(users.perpOwner);
        controller.pauseClaim(1);

        vm.prank(users.attacker);
        vm.expectRevert(Errors.NotGuardian.selector);
        controller.reduceClaim(1, REDUCED_AMOUNT, bytes32(0));
    }

    /// @dev A claim reduced to zero is cancelled but stays paused, so only the status check stops a second reduction.
    function test_reduceClaim_Reverts_ClaimNotPending() public {
        _queueAllPayouts();
        _requestAsPerp(users.taker1, CLAIM_AMOUNT);

        vm.startPrank(users.perpOwner);
        controller.pauseClaim(1);
        controller.reduceClaim(1, 0, bytes32(0));
        vm.expectRevert(Errors.ClaimNotPending.selector);
        controller.reduceClaim(1, 0, bytes32(0));
        vm.stopPrank();
    }

    function test_reduceClaim_Reverts_AmountNotDecreased() public {
        _queueAllPayouts();
        _requestAsPerp(users.taker1, CLAIM_AMOUNT);
        vm.prank(users.perpOwner);
        controller.pauseClaim(1);

        vm.prank(users.perpOwner);
        vm.expectRevert(Errors.AmountNotDecreased.selector);
        controller.reduceClaim(1, CLAIM_AMOUNT, bytes32(0)); // equal is not a decrease
    }

    function test_pauseClaim_Reverts_ClaimNotPending() public {
        _queueAllPayouts();
        _requestAsPerp(users.taker1, CLAIM_AMOUNT);
        skip(CHALLENGE_WINDOW);
        vm.prank(users.taker1);
        controller.release(1);

        vm.prank(users.perpOwner);
        vm.expectRevert(Errors.ClaimNotPending.selector);
        controller.pauseClaim(1);
    }

    function test_pauseClaim_Reverts_NotGuardian() public {
        assertFalse(_requestAsPerp(users.taker1, 500e6));
        vm.expectRevert(Errors.NotGuardian.selector);
        vm.prank(users.attacker);
        controller.pauseClaim(1);
    }

    function test_pauseReleases_Reverts_NotGuardian() public {
        vm.expectRevert(Errors.NotGuardian.selector);
        vm.prank(users.attacker);
        controller.pauseReleases();
    }

    /// @dev A cancelled claim stays paused; the governor cannot unpause it.
    function test_unpauseClaim_Reverts_ClaimNotPending() public {
        _queueAllPayouts();
        _requestAsPerp(users.taker1, CLAIM_AMOUNT);
        vm.startPrank(users.perpOwner);
        controller.pauseClaim(1);
        controller.reduceClaim(1, 0, bytes32(0));
        vm.stopPrank();

        vm.prank(address(governor));
        vm.expectRevert(Errors.ClaimNotPending.selector);
        controller.unpauseClaim(1);
    }

    function test_increaseChallengeWindow_Reverts_WindowNotIncreased() public {
        vm.prank(users.perpOwner);
        vm.expectRevert(Errors.WindowNotIncreased.selector);
        controller.increaseChallengeWindow(CHALLENGE_WINDOW);
    }

    function test_increaseChallengeWindow_Reverts_NotGuardian() public {
        vm.expectRevert(Errors.NotGuardian.selector);
        vm.prank(users.attacker);
        controller.increaseChallengeWindow(CHALLENGE_WINDOW + 1);
    }

    function test_setChallengeWindow_Reverts_ZeroWindow() public {
        vm.prank(address(governor));
        vm.expectRevert(Errors.ZeroWindow.selector);
        controller.setChallengeWindow(0);
    }

    // Happy paths

    function test_requestPayout_InstantConsumesCapacity() public {
        vm.expectEmit(address(controller));
        emit IWithdrawalController.InstantPayout(users.taker1, 30e6, CAPACITY - 30e6);
        assertTrue(_requestAsPerp(users.taker1, 30e6));
        assertEq(_rateLimit().available, CAPACITY - 30e6);
    }

    function test_requestPayout_QueuesFullAmountWithoutPartialConsumption() public {
        assertTrue(_requestAsPerp(users.taker1, 95e6));
        uint128 availableBefore = _rateLimit().available;

        vm.expectEmit(address(controller));
        emit IWithdrawalController.ClaimCreated(1, users.taker1, 20e6);
        assertFalse(_requestAsPerp(users.taker1, 20e6));

        assertEq(_rateLimit().available, availableBefore, "queued payout must not consume partial capacity");
        assertEq(
            _claim(1),
            Claim({
                originalAmount: 20e6,
                currentAmount: 20e6,
                recipient: users.taker1,
                createdAt: uint48(block.timestamp),
                status: ClaimStatus.Pending,
                paused: false
            })
        );
        assertEq(controller.nextClaimId(), 2);
        assertEq(USDC.balanceOf(address(controller)), 20e6);
        assertEq(controller.totalReserved(), 20e6);
    }

    function test_requestPayout_RefillSaturatesAtCapacity() public {
        assertTrue(_requestAsPerp(users.taker1, 90e6));
        skip(365 days);
        assertTrue(_requestAsPerp(users.taker1, 1));
        assertEq(_rateLimit().available, CAPACITY - 1, "arbitrary idle refills only to capacity");
    }

    function test_requestPayout_RefillAccruesLinearly() public {
        assertTrue(_requestAsPerp(users.taker1, 90e6)); // available: 10e6
        skip(20); // +20e6
        assertTrue(_requestAsPerp(users.taker1, 0));
        assertEq(_rateLimit().available, 30e6);
    }

    function test_requestPayout_RefillUsesElapsedTimePastTwiceLastUpdate() public {
        vm.prank(address(governor));
        controller.setRateLimit(10_000e6, 1);
        assertTrue(_requestAsPerp(users.taker1, 90e6)); // available: 10e6
        uint256 lastUpdated = _rateLimit().lastUpdated;

        vm.warp(2 * lastUpdated + 20);
        assertTrue(_requestAsPerp(users.taker1, 0));

        assertEq(_rateLimit().available, 10e6 + (block.timestamp - lastUpdated));
    }

    function test_requestPayout_RefillCheckpointsEachRefresh() public {
        assertTrue(_requestAsPerp(users.taker1, 90e6)); // available: 10e6

        skip(10);
        assertTrue(_requestAsPerp(users.taker1, 0));
        ExitRateLimit memory expectedRateLimit = ExitRateLimit({
            capacity: CAPACITY,
            available: 20e6,
            refillPerSecond: REFILL,
            lastUpdated: block.timestamp.toUint48()
        });
        assertRateLimit(controller, expectedRateLimit);

        skip(10);
        assertTrue(_requestAsPerp(users.taker1, 0));
        expectedRateLimit.available = 30e6;
        expectedRateLimit.lastUpdated = block.timestamp.toUint48();
        assertRateLimit(controller, expectedRateLimit);
    }

    function test_requestPayout_SplitPayoutsCannotExceedCapacity() public {
        assertTrue(_requestAsPerp(users.taker1, 30e6)); // 70 left
        assertTrue(_requestAsPerp(users.taker1, 60e6)); // 10 left
        assertFalse(_requestAsPerp(users.taker1, 20e6), "third payout must queue in full");
        assertFalse(_requestAsPerp(users.taker2, 11e6), "different recipient creates no extra capacity");
    }

    function test_lowerRateLimit_ClampsAvailable() public {
        vm.prank(users.perpOwner);
        controller.lowerRateLimit(40e6, 0);
        ExitRateLimit memory expectedRateLimit;
        expectedRateLimit.capacity = 40e6;
        expectedRateLimit.available = 40e6;
        expectedRateLimit.lastUpdated = block.timestamp.toUint48();
        assertRateLimit(controller, expectedRateLimit);
    }

    function test_lowerRateLimit_ZeroQueuesEverything() public {
        vm.prank(users.perpOwner);
        controller.lowerRateLimit(0, 0);
        assertFalse(_requestAsPerp(users.taker1, 1), "zero instant configuration routes every payout to escrow");
        skip(365 days);
        assertFalse(_requestAsPerp(users.taker1, 1), "zero refill accrues nothing");
    }

    function test_setRateLimit_RefreshesWithOldRateFirst() public {
        assertTrue(_requestAsPerp(users.taker1, 90e6)); // available: 10e6, old refill 1e6/s

        skip(2 days); // accrue under the old configuration first
        vm.prank(address(governor));
        controller.setRateLimit(200e6, 0);

        // 2 days elapsed at the OLD 1e6/s rate saturates at the old 100e6 cap... refill accrues up to the
        // old capacity, then the new capacity applies without retroactive refill at the new rate.
        ExitRateLimit memory expectedRateLimit;
        expectedRateLimit.capacity = 200e6;
        expectedRateLimit.available = CAPACITY;
        expectedRateLimit.lastUpdated = block.timestamp.toUint48();
        assertRateLimit(controller, expectedRateLimit);
    }

    function test_release_TransferFailurePropagatesThenReleases() public {
        uint256 balanceBefore = USDC.balanceOf(users.taker1);
        _queueAllPayouts();
        _requestAsPerp(users.taker1, CLAIM_AMOUNT);

        Claim memory expected = _claim(1);
        uint256 controllerBefore = USDC.balanceOf(address(controller));
        skip(CHALLENGE_WINDOW);
        vm.mockCallRevert(
            USDC, abi.encodeWithSignature("transfer(address,uint256)", users.taker1, CLAIM_AMOUNT), bytes("")
        );
        vm.expectRevert(SafeTransferLib.TransferFailed.selector);
        controller.release(1);
        vm.clearMockedCalls();

        expected.status = ClaimStatus.Completed;
        vm.expectEmit(address(controller));
        emit IWithdrawalController.ClaimReleased(1, users.taker1, CLAIM_AMOUNT);
        vm.prank(users.taker1);
        controller.release(1);

        assertEq(USDC.balanceOf(users.taker1), balanceBefore + CLAIM_AMOUNT);
        assertEq(controller.totalReserved(), 0);
        assertEq(_claim(1), expected);
        assertEq(USDC.balanceOf(address(controller)), controllerBefore - CLAIM_AMOUNT);
    }

    function test_release_LargerThanBucketCapacity_DoesNotTouchBucket() public {
        uint256 balanceBefore = USDC.balanceOf(users.taker1);
        _requestAsPerp(users.taker1, 500e6); // exceeds bucket -> queued
        uint128 availableBefore = _rateLimit().available;

        skip(CHALLENGE_WINDOW);
        vm.prank(users.taker1);
        controller.release(1);

        assertEq(
            USDC.balanceOf(users.taker1),
            balanceBefore + 500e6,
            "queued claim releases in full regardless of bucket capacity"
        );
        assertEq(_rateLimit().available, availableBefore, "release consumes no bucket capacity");
    }

    function test_reduceClaim_ToZeroCancels() public {
        _queueAllPayouts();
        _requestAsPerp(users.taker1, CLAIM_AMOUNT);
        Claim memory first = _claim(1);

        skip(1);
        _requestAsPerp(users.taker2, REDUCED_AMOUNT);
        assertEq(_claim(1), first);
        Claim memory sibling = _claim(2);

        skip(1);
        {
            uint256 ownerBefore = USDC.balanceOf(users.perpOwner);
            uint256 controllerBefore = USDC.balanceOf(address(controller));
            vm.startPrank(users.perpOwner);
            controller.pauseClaim(1);
            controller.reduceClaim(1, 0, bytes32(0));
            vm.stopPrank();

            assertEq(USDC.balanceOf(users.perpOwner), ownerBefore + CLAIM_AMOUNT);
            assertEq(USDC.balanceOf(address(controller)), controllerBefore - CLAIM_AMOUNT);
        }
        first.currentAmount = 0;
        first.status = ClaimStatus.Cancelled;
        first.paused = true;
        assertEq(_claim(1), first);
        assertEq(_claim(2), sibling);
        assertEq(controller.nextClaimId(), 3);
        assertEq(controller.totalReserved(), REDUCED_AMOUNT);

        skip(1);
        vm.expectEmit(address(controller));
        emit IWithdrawalController.ClaimCreated(3, users.taker1, CLAIM_AMOUNT);
        assertFalse(_requestAsPerp(users.taker1, CLAIM_AMOUNT));
        assertEq(
            _claim(3),
            Claim(CLAIM_AMOUNT, CLAIM_AMOUNT, users.taker1, uint48(block.timestamp), ClaimStatus.Pending, false)
        );
        assertEq(_claim(1), first);
        assertEq(_claim(2), sibling);
        assertEq(controller.nextClaimId(), 4);
        assertEq(controller.totalReserved(), uint256(REDUCED_AMOUNT) + CLAIM_AMOUNT);
        assertEq(USDC.balanceOf(address(controller)), uint256(REDUCED_AMOUNT) + CLAIM_AMOUNT);
        skip(CHALLENGE_WINDOW);
        vm.expectRevert(Errors.ClaimNotPending.selector);
        vm.prank(users.taker1);
        controller.release(1);
    }

    function test_reduceClaim_TransferFailurePropagatesThenPaysPerpOwner() public {
        uint256 ownerBefore = USDC.balanceOf(users.perpOwner);
        uint256 recipientBefore = USDC.balanceOf(users.taker1);
        _queueAllPayouts();
        _requestAsPerp(users.taker1, CLAIM_AMOUNT);

        vm.prank(users.perpOwner);
        controller.pauseClaim(1);
        vm.mockCallRevert(
            USDC,
            abi.encodeWithSignature("transfer(address,uint256)", users.perpOwner, CLAIM_AMOUNT - REDUCED_AMOUNT),
            bytes("")
        );
        vm.expectRevert(SafeTransferLib.TransferFailed.selector);
        vm.prank(users.perpOwner);
        controller.reduceClaim(1, REDUCED_AMOUNT, bytes32("evidence"));
        vm.clearMockedCalls();

        vm.prank(users.perpOwner);
        vm.expectEmit(address(controller));
        emit IWithdrawalController.ClaimReduced(1, CLAIM_AMOUNT, REDUCED_AMOUNT, bytes32("evidence"), users.perpOwner);
        controller.reduceClaim(1, REDUCED_AMOUNT, bytes32("evidence"));

        assertEq(_claim(1).currentAmount, REDUCED_AMOUNT);
        assertEq(_claim(1).originalAmount, CLAIM_AMOUNT);
        assertEq(controller.totalReserved(), REDUCED_AMOUNT);
        assertEq(
            USDC.balanceOf(users.perpOwner),
            ownerBefore + CLAIM_AMOUNT - REDUCED_AMOUNT,
            "removed amount paid to the market owner"
        );

        vm.prank(address(governor));
        controller.unpauseClaim(1);
        skip(CHALLENGE_WINDOW);
        vm.prank(users.taker1);
        controller.release(1);
        assertEq(
            USDC.balanceOf(users.taker1),
            recipientBefore + REDUCED_AMOUNT,
            "claim releases only the adjusted entitlement"
        );
    }

    function test_increaseChallengeWindow_RetroactiveToPendingClaims() public {
        _queueAllPayouts();
        _requestAsPerp(users.taker1, CLAIM_AMOUNT);

        skip(CHALLENGE_WINDOW - 1 hours); // almost mature
        vm.prank(users.perpOwner);
        controller.increaseChallengeWindow(CHALLENGE_WINDOW + 7 days);

        skip(2 hours); // would have matured under the old window
        vm.expectRevert(Errors.ClaimNotReady.selector);
        vm.prank(users.taker1);
        controller.release(1);

        skip(7 days);
        vm.prank(users.taker1);
        controller.release(1);
    }

    function test_setChallengeWindow_ReductionRequiresGovernor() public {
        vm.expectRevert(Errors.NotGovernor.selector);
        vm.prank(users.attacker);
        controller.setChallengeWindow(1 hours);

        vm.prank(users.perpOwner); // the guardian may restrict, never loosen
        vm.expectRevert(Errors.NotGovernor.selector);
        controller.setChallengeWindow(1 hours);

        vm.prank(address(governor));
        controller.setChallengeWindow(1 hours);
        assertEq(controller.challengeWindow(), 1 hours);
    }

    /// @dev The guardian may restrict instantly but must wait out the timelock to reopen: emergency
    /// shutdown is immediate, reopening is delayed and reviewable.
    function test_unpauseReleases_RequiresGovernor() public {
        vm.prank(users.perpOwner);
        controller.pauseReleases();

        vm.prank(users.perpOwner);
        vm.expectRevert(Errors.NotGovernor.selector);
        controller.unpauseReleases();

        vm.prank(address(governor));
        controller.unpauseReleases();
        assertFalse(controller.releasesPaused());
    }

    function test_unpauseClaim_RequiresGovernor() public {
        _queueAllPayouts();
        _requestAsPerp(users.taker1, CLAIM_AMOUNT);
        vm.prank(users.perpOwner);
        controller.pauseClaim(1);

        vm.prank(users.perpOwner);
        vm.expectRevert(Errors.NotGovernor.selector);
        controller.unpauseClaim(1);

        vm.prank(address(governor));
        controller.unpauseClaim(1);
        assertFalse(_claim(1).paused);
    }

    /// @dev Guardianship is resolved live from the Perp, so a market ownership transfer moves it.
    function test_pauseReleases_GuardianFollowsPerpOwner() public {
        address newOwner = users.maker2;
        vm.prank(users.perpOwner);
        perp.transferOwnership(newOwner);

        vm.prank(users.perpOwner);
        vm.expectRevert(Errors.NotGuardian.selector);
        controller.pauseReleases();

        vm.prank(newOwner);
        controller.pauseReleases();
        assertTrue(controller.releasesPaused());
    }

    // Helpers

    /// @dev The guardian lowers the instant bucket to zero, so every later payout queues as a claim.
    function _queueAllPayouts() internal {
        vm.prank(users.perpOwner);
        controller.lowerRateLimit(0, 0);
    }

    function _requestAsPerp(address recipient, uint128 amount) internal returns (bool instant) {
        vm.prank(address(perp));
        instant = controller.requestPayout(recipient, amount);
        // mirror the Perp: escrow the full amount with the controller on the queued path
        if (!instant) deal(USDC, address(controller), USDC.balanceOf(address(controller)) + amount);
    }

    function _rateLimit() internal view returns (ExitRateLimit memory l) {
        (l.capacity, l.available, l.refillPerSecond, l.lastUpdated) = controller.rateLimit();
    }

    function _claim(uint256 id) internal view returns (Claim memory c) {
        (c.originalAmount, c.currentAmount, c.recipient, c.createdAt, c.status, c.paused) = controller.claims(id);
    }
}
