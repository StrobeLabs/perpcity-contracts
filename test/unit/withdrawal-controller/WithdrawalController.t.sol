// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IWithdrawalController} from "src/interfaces/IWithdrawalController.sol";
import {Base} from "../../Base.sol";
import {WithdrawalController} from "src/WithdrawalController.sol";
import {Claim, ClaimStatus, ExitRateLimit, WithdrawalConfig} from "src/libraries/Structs.sol";
import {USDC} from "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";

/// @dev Exercises the controller in isolation: a fresh controller is bound to a real market whose address we
/// prank (the market's own controller stays untouched), and USDC is dealt directly to mirror the escrow pushes
/// the real Perp performs on the queued path.
contract WithdrawalControllerTest is Base {
    using SafeTransferLib for address;

    uint128 internal constant CAPACITY = 100e6;
    uint128 internal constant REFILL = 1e6; // per second

    WithdrawalController internal controller;

    function setUp() public override {
        vm.warp(1_700_000_000);
        super.setUp();
        controller = new WithdrawalController();
        controller.initialize(
            address(perp),
            WithdrawalConfig({capacity: CAPACITY, refillPerSecond: REFILL, challengeWindow: CHALLENGE_WINDOW})
        );
    }

    function requestAsPerp(address recipient, uint128 amount) internal returns (bool instant) {
        vm.prank(address(perp));
        instant = controller.requestPayout(recipient, amount);
        // mirror the Perp: escrow the full amount with the controller on the queued path
        if (!instant) deal(USDC, address(controller), USDC.balanceOf(address(controller)) + amount);
    }

    function rateLimit() internal view returns (ExitRateLimit memory l) {
        (l.capacity, l.available, l.refillPerSecond, l.lastUpdated) = controller.rateLimit();
    }

    function claim(uint256 id) internal view returns (Claim memory c) {
        (c.originalAmount, c.currentAmount, c.recipient, c.createdAt, c.status, c.paused) = controller.claims(id);
    }

    /* INITIALIZATION */

    function test_initialize_Reverts_AlreadyInitialized() public {
        vm.expectRevert(Errors.AlreadyInitialized.selector);
        controller.initialize(
            address(perp),
            WithdrawalConfig({capacity: CAPACITY, refillPerSecond: REFILL, challengeWindow: CHALLENGE_WINDOW})
        );
    }

    function test_initialize_Reverts_ZeroAddress() public {
        WithdrawalController fresh = new WithdrawalController();
        vm.expectRevert(Errors.ZeroAddress.selector);
        fresh.initialize(
            address(0),
            WithdrawalConfig({capacity: CAPACITY, refillPerSecond: REFILL, challengeWindow: CHALLENGE_WINDOW})
        );
    }

    /* TOKEN BUCKET */

    function test_requestPayout_Reverts_ZeroRecipient() public {
        vm.prank(address(perp));
        vm.expectRevert(Errors.ZeroAddress.selector);
        controller.requestPayout(address(0), 1e6);
    }

    function test_requestPayout_Reverts_NotPerp() public {
        vm.expectRevert(Errors.NotPerp.selector);
        controller.requestPayout(users.taker1, 1e6);
    }

    /// @dev Tightening may hold either value steady, but never raise one - that is the timelocked path.
    function test_lowerRateLimit_Reverts_WhenEitherValueIncreases() public {
        vm.prank(users.perpOwner);
        vm.expectRevert(Errors.AmountNotDecreased.selector);
        controller.lowerRateLimit(CAPACITY + 1, REFILL);

        vm.prank(users.perpOwner);
        vm.expectRevert(Errors.AmountNotDecreased.selector);
        controller.lowerRateLimit(CAPACITY, REFILL + 1);

        vm.prank(users.perpOwner);
        controller.lowerRateLimit(CAPACITY, REFILL); // holding both steady is a no-op tighten
    }

    function test_setRateLimit_Reverts_NotGovernor() public {
        vm.expectRevert(Errors.NotGovernor.selector);
        controller.setRateLimit(200e6, REFILL);
    }

    function test_requestPayout_InstantConsumesCapacity() public {
        vm.expectEmit(address(controller));
        emit IWithdrawalController.InstantPayout(users.taker1, 30e6, CAPACITY - 30e6);
        assertTrue(requestAsPerp(users.taker1, 30e6));
        assertEq(rateLimit().available, CAPACITY - 30e6);
    }

    function test_requestPayout_QueuesFullAmountWithoutPartialConsumption() public {
        assertTrue(requestAsPerp(users.taker1, 95e6));
        uint128 availableBefore = rateLimit().available;

        vm.expectEmit(address(controller));
        emit IWithdrawalController.ClaimCreated(1, users.taker1, 20e6);
        assertFalse(requestAsPerp(users.taker1, 20e6));

        assertEq(rateLimit().available, availableBefore, "queued payout must not consume partial capacity");
        assertEq(claim(1).currentAmount, 20e6);
        assertEq(controller.totalReserved(), 20e6);
    }

    function test_refill_SaturatesAtCapacity() public {
        assertTrue(requestAsPerp(users.taker1, 90e6));
        skip(365 days);
        assertTrue(requestAsPerp(users.taker1, 1));
        assertEq(rateLimit().available, CAPACITY - 1, "arbitrary idle refills only to capacity");
    }

    function test_refill_AccruesLinearly() public {
        assertTrue(requestAsPerp(users.taker1, 90e6)); // available: 10e6
        skip(20); // +20e6
        assertTrue(requestAsPerp(users.taker1, 0));
        assertEq(rateLimit().available, 30e6);
    }

    function test_refill_UsesElapsedTimePastTwiceLastUpdate() public {
        executeViaGovernor(address(controller), abi.encodeCall(controller.setRateLimit, (10_000e6, 1)));
        assertTrue(requestAsPerp(users.taker1, 90e6)); // available: 10e6
        uint256 lastUpdated = rateLimit().lastUpdated;

        vm.warp(2 * lastUpdated + 20);
        assertTrue(requestAsPerp(users.taker1, 0));

        assertEq(rateLimit().available, 10e6 + (block.timestamp - lastUpdated));
    }

    function test_refill_CheckpointsEachRefresh() public {
        assertTrue(requestAsPerp(users.taker1, 90e6)); // available: 10e6

        skip(10);
        assertTrue(requestAsPerp(users.taker1, 0));
        assertEq(rateLimit().available, 20e6);
        assertEq(rateLimit().lastUpdated, block.timestamp);

        skip(10);
        assertTrue(requestAsPerp(users.taker1, 0));
        assertEq(rateLimit().available, 30e6, "second refill starts from the latest checkpoint");
        assertEq(rateLimit().lastUpdated, block.timestamp);
    }

    function test_splitPayouts_CannotExceedCapacity() public {
        assertTrue(requestAsPerp(users.taker1, 30e6)); // 70 left
        assertTrue(requestAsPerp(users.taker1, 60e6)); // 10 left
        assertFalse(requestAsPerp(users.taker1, 20e6), "third payout must queue in full");
        assertFalse(requestAsPerp(users.taker2, 11e6), "different recipient creates no extra capacity");
    }

    function test_lowerRateLimit_ClampsAvailable() public {
        vm.prank(users.perpOwner);
        controller.lowerRateLimit(40e6, 0);
        assertEq(rateLimit().capacity, 40e6);
        assertEq(rateLimit().available, 40e6, "available clamps to the new capacity immediately");
    }

    function test_lowerRateLimit_ZeroQueuesEverything() public {
        vm.prank(users.perpOwner);
        controller.lowerRateLimit(0, 0);
        assertFalse(requestAsPerp(users.taker1, 1), "zero instant configuration routes every payout to escrow");
        skip(365 days);
        assertFalse(requestAsPerp(users.taker1, 1), "zero refill accrues nothing");
    }

    function test_setRateLimit_RefreshesWithOldRateFirst() public {
        assertTrue(requestAsPerp(users.taker1, 90e6)); // available: 10e6, old refill 1e6/s

        skip(2 days); // accrue under the old configuration first
        vm.prank(address(marketGovernor));
        controller.setRateLimit(200e6, 0);

        // 2 days elapsed at the OLD 1e6/s rate saturates at the old 100e6 cap... refill accrues up to the
        // old capacity, then the new capacity applies without retroactive refill at the new rate.
        assertEq(rateLimit().capacity, 200e6);
        assertEq(rateLimit().available, CAPACITY, "elapsed capacity accrued under the previous configuration");
        assertEq(rateLimit().refillPerSecond, 0);
    }

    /* CLAIM LIFECYCLE */

    function test_release_Reverts_ClaimNotReady() public {
        vm.prank(users.perpOwner);
        controller.lowerRateLimit(0, 0);
        requestAsPerp(users.taker1, 50e6);

        skip(CHALLENGE_WINDOW - 1);
        vm.expectRevert(Errors.ClaimNotReady.selector);
        controller.release(1);
    }

    function test_release_Reverts_DoubleRelease() public {
        vm.prank(users.perpOwner);
        controller.lowerRateLimit(0, 0);
        requestAsPerp(users.taker1, 50e6);
        skip(CHALLENGE_WINDOW);
        controller.release(1);

        vm.expectRevert(Errors.ClaimNotPending.selector);
        controller.release(1);
    }

    function test_release_Reverts_ReleasesArePaused() public {
        vm.prank(users.perpOwner);
        controller.lowerRateLimit(0, 0);
        requestAsPerp(users.taker1, 50e6);
        skip(CHALLENGE_WINDOW);

        vm.prank(users.perpOwner);
        controller.pauseReleases();
        vm.expectRevert(Errors.ReleasesArePaused.selector);
        controller.release(1);

        vm.prank(address(marketGovernor));
        controller.unpauseReleases();
        controller.release(1);
    }

    function test_release_Reverts_ClaimIsPaused() public {
        vm.prank(users.perpOwner);
        controller.lowerRateLimit(0, 0);
        requestAsPerp(users.taker1, 50e6);
        skip(CHALLENGE_WINDOW);

        vm.prank(users.perpOwner);
        controller.pauseClaim(1);
        vm.expectRevert(Errors.ClaimIsPaused.selector);
        controller.release(1);
    }

    function test_release_AfterWindow() public {
        uint256 balanceBefore = USDC.balanceOf(users.taker1);
        vm.prank(users.perpOwner);
        controller.lowerRateLimit(0, 0);
        requestAsPerp(users.taker1, 50e6);

        skip(CHALLENGE_WINDOW);
        vm.expectEmit(address(controller));
        emit IWithdrawalController.ClaimReleased(1, users.taker1, 50e6);
        controller.release(1);

        assertEq(USDC.balanceOf(users.taker1), balanceBefore + 50e6);
        assertEq(controller.totalReserved(), 0);
        assertEq(uint8(claim(1).status), uint8(ClaimStatus.Completed));
    }

    function test_release_LargerThanBucketCapacity_DoesNotTouchBucket() public {
        uint256 balanceBefore = USDC.balanceOf(users.taker1);
        requestAsPerp(users.taker1, 500e6); // exceeds bucket -> queued
        uint128 availableBefore = rateLimit().available;

        skip(CHALLENGE_WINDOW);
        controller.release(1);

        assertEq(
            USDC.balanceOf(users.taker1),
            balanceBefore + 500e6,
            "queued claim releases in full regardless of bucket capacity"
        );
        (, uint128 availableAfter,,) = controller.rateLimit();
        assertEq(availableAfter, availableBefore, "release consumes no bucket capacity");
    }

    /* GUARDIAN CLAIM ADJUSTMENT */

    function test_reduceClaim_Reverts_ClaimNotPaused() public {
        vm.prank(users.perpOwner);
        controller.lowerRateLimit(0, 0);
        requestAsPerp(users.taker1, 50e6);

        vm.prank(users.perpOwner);
        vm.expectRevert(Errors.ClaimNotPaused.selector);
        controller.reduceClaim(1, 20e6, bytes32(0));
    }

    function test_reduceClaim_Reverts_NotGuardian() public {
        vm.prank(users.perpOwner);
        controller.lowerRateLimit(0, 0);
        requestAsPerp(users.taker1, 50e6);
        vm.prank(users.perpOwner);
        controller.pauseClaim(1);

        vm.prank(users.taker1); // a non-owner cannot adjust claims
        vm.expectRevert(Errors.NotGuardian.selector);
        controller.reduceClaim(1, 20e6, bytes32(0));
    }

    function test_pauseClaim_Reverts_ClaimNotPending() public {
        vm.prank(users.perpOwner);
        controller.lowerRateLimit(0, 0);
        requestAsPerp(users.taker1, 50e6);
        skip(CHALLENGE_WINDOW);
        controller.release(1);

        vm.prank(users.perpOwner);
        vm.expectRevert(Errors.ClaimNotPending.selector);
        controller.pauseClaim(1);
    }

    /// @dev A claim reduced to zero is cancelled but stays paused, so only the status check stops a second reduction.
    function test_reduceClaim_Reverts_ClaimNotPending() public {
        vm.prank(users.perpOwner);
        controller.lowerRateLimit(0, 0);
        requestAsPerp(users.taker1, 50e6);

        vm.startPrank(users.perpOwner);
        controller.pauseClaim(1);
        controller.reduceClaim(1, 0, bytes32(0));
        vm.expectRevert(Errors.ClaimNotPending.selector);
        controller.reduceClaim(1, 0, bytes32(0));
        vm.stopPrank();
    }

    function test_reduceClaim_Reverts_AmountNotDecreased() public {
        vm.prank(users.perpOwner);
        controller.lowerRateLimit(0, 0);
        requestAsPerp(users.taker1, 50e6);
        vm.prank(users.perpOwner);
        controller.pauseClaim(1);

        vm.prank(users.perpOwner);
        vm.expectRevert(Errors.AmountNotDecreased.selector);
        controller.reduceClaim(1, 50e6, bytes32(0)); // equal is not a decrease
    }

    function test_reduceClaim_PaysRemovedAmountToMarketOwner() public {
        uint256 ownerBefore = USDC.balanceOf(users.perpOwner);
        uint256 recipientBefore = USDC.balanceOf(users.taker1);
        vm.prank(users.perpOwner);
        controller.lowerRateLimit(0, 0);
        requestAsPerp(users.taker1, 50e6);

        vm.prank(users.perpOwner);
        controller.pauseClaim(1);
        vm.prank(users.perpOwner);
        vm.expectEmit(address(controller));
        emit IWithdrawalController.ClaimReduced(1, 50e6, 20e6, bytes32("evidence"), users.perpOwner);
        controller.reduceClaim(1, 20e6, bytes32("evidence"));

        assertEq(claim(1).currentAmount, 20e6);
        assertEq(claim(1).originalAmount, 50e6);
        assertEq(controller.totalReserved(), 20e6);
        assertEq(USDC.balanceOf(users.perpOwner), ownerBefore + 30e6, "removed amount paid to the market owner");

        vm.prank(address(marketGovernor));
        controller.unpauseClaim(1);
        skip(CHALLENGE_WINDOW);
        controller.release(1);
        assertEq(USDC.balanceOf(users.taker1), recipientBefore + 20e6, "claim releases only the adjusted entitlement");
    }

    function test_reduceClaim_ToZeroCancels() public {
        vm.prank(users.perpOwner);
        controller.lowerRateLimit(0, 0);
        requestAsPerp(users.taker1, 50e6);

        vm.startPrank(users.perpOwner);
        controller.pauseClaim(1);
        controller.reduceClaim(1, 0, bytes32(0));
        vm.stopPrank();

        assertEq(uint8(claim(1).status), uint8(ClaimStatus.Cancelled));
        skip(CHALLENGE_WINDOW);
        vm.expectRevert(Errors.ClaimNotPending.selector);
        controller.release(1);
    }

    /* CHALLENGE WINDOW */

    function test_increaseChallengeWindow_Reverts_WindowNotIncreased() public {
        vm.prank(users.perpOwner);
        vm.expectRevert(Errors.WindowNotIncreased.selector);
        controller.increaseChallengeWindow(CHALLENGE_WINDOW);
    }

    function test_initialize_Reverts_ZeroWindow() public {
        WithdrawalController fresh = new WithdrawalController();
        vm.expectRevert(Errors.ZeroWindow.selector);
        fresh.initialize(
            address(perp), WithdrawalConfig({capacity: CAPACITY, refillPerSecond: REFILL, challengeWindow: 0})
        );
    }

    function test_setChallengeWindow_Reverts_ZeroWindow() public {
        vm.prank(address(marketGovernor));
        vm.expectRevert(Errors.ZeroWindow.selector);
        controller.setChallengeWindow(0);
    }

    function test_increaseChallengeWindow_RetroactiveToPendingClaims() public {
        vm.prank(users.perpOwner);
        controller.lowerRateLimit(0, 0);
        requestAsPerp(users.taker1, 50e6);

        skip(CHALLENGE_WINDOW - 1 hours); // almost mature
        vm.prank(users.perpOwner);
        controller.increaseChallengeWindow(CHALLENGE_WINDOW + 7 days);

        skip(2 hours); // would have matured under the old window
        vm.expectRevert(Errors.ClaimNotReady.selector);
        controller.release(1);

        skip(7 days);
        controller.release(1);
    }

    function test_setChallengeWindow_ReductionRequiresTimelock() public {
        vm.expectRevert(Errors.NotGovernor.selector);
        controller.setChallengeWindow(1 hours);

        vm.prank(users.perpOwner); // the guardian may restrict, never loosen
        vm.expectRevert(Errors.NotGovernor.selector);
        controller.setChallengeWindow(1 hours);

        vm.prank(address(marketGovernor));
        controller.setChallengeWindow(1 hours);
        assertEq(controller.challengeWindow(), 1 hours);
    }

    /* ROLES & TIMELOCK */

    function test_guardianFunctions_Reverts_NotGuardian() public {
        vm.expectRevert(Errors.NotGuardian.selector);
        controller.pauseReleases();
        vm.expectRevert(Errors.NotGuardian.selector);
        controller.lowerRateLimit(0, 0);
        vm.expectRevert(Errors.NotGuardian.selector);
        controller.increaseChallengeWindow(CHALLENGE_WINDOW + 1);
    }

    /// @dev A cancelled claim stays paused; the governor cannot unpause it.
    function test_unpauseClaim_Reverts_ClaimNotPending() public {
        vm.prank(users.perpOwner);
        controller.lowerRateLimit(0, 0);
        requestAsPerp(users.taker1, 50e6);
        vm.startPrank(users.perpOwner);
        controller.pauseClaim(1);
        controller.reduceClaim(1, 0, bytes32(0));
        vm.stopPrank();

        vm.prank(address(marketGovernor));
        vm.expectRevert(Errors.ClaimNotPending.selector);
        controller.unpauseClaim(1);
    }

    /// @dev The guardian may restrict instantly but must wait out the timelock to reopen: emergency
    /// shutdown is immediate, reopening is delayed and reviewable.
    function test_unpauseReleases_RequiresTimelock() public {
        vm.prank(users.perpOwner);
        controller.pauseReleases();

        vm.prank(users.perpOwner);
        vm.expectRevert(Errors.NotGovernor.selector);
        controller.unpauseReleases();

        vm.prank(address(marketGovernor));
        controller.unpauseReleases();
        assertFalse(controller.releasesPaused());
    }

    function test_unpauseClaim_RequiresTimelock() public {
        vm.prank(users.perpOwner);
        controller.lowerRateLimit(0, 0);
        requestAsPerp(users.taker1, 50e6);
        vm.prank(users.perpOwner);
        controller.pauseClaim(1);

        vm.prank(users.perpOwner);
        vm.expectRevert(Errors.NotGovernor.selector);
        controller.unpauseClaim(1);

        vm.prank(address(marketGovernor));
        controller.unpauseClaim(1);
        (,,,,, bool paused) = controller.claims(1);
        assertFalse(paused);
    }

    /// @dev Guardianship is resolved live from the Perp, so a market ownership transfer moves it.
    function test_guardian_FollowsMarketOwner() public {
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

    function test_pauseClaim_Reverts_NotGuardian() public {
        assertFalse(requestAsPerp(users.taker1, 500e6));
        vm.expectRevert(Errors.NotGuardian.selector);
        vm.prank(users.attacker);
        controller.pauseClaim(1);
        assertFalse(claim(1).paused);
    }

    function test_release_Reverts_TransferFailedAndPreservesClaim() public {
        assertFalse(requestAsPerp(users.taker1, 500e6));
        skip(CHALLENGE_WINDOW);
        bytes32 beforeClaim = keccak256(abi.encode(claim(1)));
        uint256 beforeBalance = USDC.balanceOf(users.taker1);
        vm.mockCall(USDC, abi.encodeWithSignature("transfer(address,uint256)", users.taker1, 500e6), abi.encode(false));
        vm.expectRevert(SafeTransferLib.TransferFailed.selector);
        controller.release(1);
        assertEq(keccak256(abi.encode(claim(1))), beforeClaim);
        assertEq(controller.totalReserved(), 500e6);
        assertEq(USDC.balanceOf(address(controller)), 500e6);
        assertEq(USDC.balanceOf(users.taker1), beforeBalance);
        vm.clearMockedCalls();
        controller.release(1);
        assertEq(controller.totalReserved(), 0);
        assertEq(uint8(claim(1).status), uint8(ClaimStatus.Completed));
        assertEq(USDC.balanceOf(users.taker1), beforeBalance + 500e6);
    }

    function test_reduceClaim_Reverts_TransferFailedAndPreservesReduction() public {
        _assertFailedReduction(250e6);
    }

    function test_reduceClaim_Reverts_TransferFailedAndPreservesCancellation() public {
        _assertFailedReduction(0);
    }

    function _assertFailedReduction(uint128 remaining) internal {
        assertFalse(requestAsPerp(users.taker1, 500e6));
        vm.prank(users.perpOwner);
        controller.pauseClaim(1);
        bytes32 beforeClaim = keccak256(abi.encode(claim(1)));
        uint256 beforeBalance = USDC.balanceOf(users.perpOwner);
        vm.mockCall(
            USDC,
            abi.encodeWithSignature("transfer(address,uint256)", users.perpOwner, 500e6 - remaining),
            abi.encode(false)
        );
        vm.expectRevert(SafeTransferLib.TransferFailed.selector);
        vm.prank(users.perpOwner);
        controller.reduceClaim(1, remaining, bytes32("evidence"));
        assertEq(keccak256(abi.encode(claim(1))), beforeClaim);
        assertEq(controller.totalReserved(), 500e6);
        assertEq(USDC.balanceOf(address(controller)), 500e6);
        assertEq(USDC.balanceOf(users.perpOwner), beforeBalance);
        vm.clearMockedCalls();
        vm.prank(users.perpOwner);
        controller.reduceClaim(1, remaining, bytes32("evidence"));
        assertEq(claim(1).currentAmount, remaining);
        assertEq(uint8(claim(1).status), uint8(remaining == 0 ? ClaimStatus.Cancelled : ClaimStatus.Pending));
        assertEq(controller.totalReserved(), remaining);
        assertEq(USDC.balanceOf(users.perpOwner), beforeBalance + 500e6 - remaining);
    }
}
