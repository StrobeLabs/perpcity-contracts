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

/// @dev Stands in for the bound Perp: exposes the market owner (the controller's guardian, and the recipient
/// of reduced claim amounts) and the market governor.
contract MockPerp {
    address public owner;
    address public governor;

    constructor(address owner_, address governor_) {
        owner = owner_;
        governor = governor_;
    }
}

/// @dev Exercises the controller in isolation: the "perp" is a mock whose address we prank, and USDC is
/// dealt directly to mirror the escrow pushes the real Perp performs on the queued path.
contract WithdrawalControllerTest is Test {
    using SafeTransferLib for address;

    uint128 internal constant CAPACITY = 100e6;
    uint128 internal constant REFILL = 1e6; // per second
    uint48 internal constant WINDOW = 1 days;
    address internal GOVERNOR = makeAddr("GOVERNOR");

    WithdrawalController internal controller;
    MockPerp internal perp;

    address internal GUARDIAN = makeAddr("GUARDIAN"); // the market owner
    address internal RECIPIENT = makeAddr("RECIPIENT");

    function setUp() public {
        vm.warp(1_700_000_000);
        deployCodeTo("TestnetUSDC.sol", abi.encode(GUARDIAN), USDC);
        perp = new MockPerp(GUARDIAN, GOVERNOR);
        controller = new WithdrawalController();
        controller.initialize(address(perp), CAPACITY, REFILL, WINDOW);
    }

    function requestAsPerp(address recipient, uint128 amount) internal returns (bool instant) {
        vm.prank(address(perp));
        instant = controller.requestPayout(recipient, amount);
        // mirror the Perp: escrow the full amount with the controller on the queued path
        if (!instant) deal(USDC, address(controller), USDC.balanceOf(address(controller)) + amount);
    }

    /// @dev Loosening actions are callable only by the governance timelock; the schedule/execute flow itself
    /// is OpenZeppelin's and is covered end to end in WithdrawalFlows.
    function executeTimelocked(bytes memory data) internal {
        vm.prank(GOVERNOR);
        (bool ok,) = address(controller).call(data);
        require(ok, "timelocked call failed");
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
        controller.initialize(address(perp), CAPACITY, REFILL, WINDOW);
    }

    function test_initialize_Reverts_ZeroAddress() public {
        WithdrawalController fresh = new WithdrawalController();
        vm.expectRevert(ZeroAddress.selector);
        fresh.initialize(address(0), CAPACITY, REFILL, WINDOW);
    }

    /* TOKEN BUCKET */

    function test_requestPayout_InstantConsumesCapacity() public {
        assertTrue(requestAsPerp(RECIPIENT, 30e6));
        assertEq(rateLimit().available, CAPACITY - 30e6);
    }

    function test_requestPayout_Reverts_ZeroRecipient() public {
        vm.prank(address(perp));
        vm.expectRevert(ZeroAddress.selector);
        controller.requestPayout(address(0), 1e6);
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

    function test_lowerRateLimit_ClampsAvailable() public {
        vm.prank(GUARDIAN);
        controller.lowerRateLimit(40e6, 0);
        assertEq(rateLimit().capacity, 40e6);
        assertEq(rateLimit().available, 40e6, "available clamps to the new capacity immediately");
    }

    function test_lowerRateLimit_ZeroQueuesEverything() public {
        vm.prank(GUARDIAN);
        controller.lowerRateLimit(0, 0);
        assertFalse(requestAsPerp(RECIPIENT, 1), "zero instant configuration routes every payout to escrow");
        skip(365 days);
        assertFalse(requestAsPerp(RECIPIENT, 1), "zero refill accrues nothing");
    }

    /// @dev Tightening may hold either value steady, but never raise one - that is the timelocked path.
    function test_lowerRateLimit_Reverts_WhenEitherValueIncreases() public {
        vm.prank(GUARDIAN);
        vm.expectRevert(AmountNotDecreased.selector);
        controller.lowerRateLimit(CAPACITY + 1, REFILL);

        vm.prank(GUARDIAN);
        vm.expectRevert(AmountNotDecreased.selector);
        controller.lowerRateLimit(CAPACITY, REFILL + 1);

        vm.prank(GUARDIAN);
        controller.lowerRateLimit(CAPACITY, REFILL); // holding both steady is a no-op tighten
    }

    function test_setRateLimit_Reverts_NotGovernor() public {
        vm.expectRevert(NotGovernor.selector);
        controller.setRateLimit(200e6, REFILL);
    }

    function test_setRateLimit_RefreshesWithOldRateFirst() public {
        assertTrue(requestAsPerp(RECIPIENT, 90e6)); // available: 10e6, old refill 1e6/s

        skip(2 days); // accrue under the old configuration first
        vm.prank(GOVERNOR);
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
        controller.lowerRateLimit(0, 0);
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
        controller.lowerRateLimit(0, 0);
        requestAsPerp(RECIPIENT, 50e6);

        skip(WINDOW - 1);
        vm.expectRevert(ClaimNotReady.selector);
        controller.release(1);
    }

    function test_release_Reverts_DoubleRelease() public {
        vm.prank(GUARDIAN);
        controller.lowerRateLimit(0, 0);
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
        controller.lowerRateLimit(0, 0);
        requestAsPerp(RECIPIENT, 50e6);
        skip(WINDOW);

        vm.prank(GUARDIAN);
        controller.pauseReleases();
        vm.expectRevert(ReleasesArePaused.selector);
        controller.release(1);

        executeTimelocked(abi.encodeCall(WithdrawalController.unpauseReleases, ()));
        controller.release(1);
    }

    function test_release_Reverts_ClaimIsPaused() public {
        vm.prank(GUARDIAN);
        controller.lowerRateLimit(0, 0);
        requestAsPerp(RECIPIENT, 50e6);
        skip(WINDOW);

        vm.prank(GUARDIAN);
        controller.pauseClaim(1);
        vm.expectRevert(ClaimIsPaused.selector);
        controller.release(1);
    }

    /* GUARDIAN CLAIM ADJUSTMENT */

    function test_reduceClaim_PaysRemovedAmountToMarketOwner() public {
        vm.prank(GUARDIAN);
        controller.lowerRateLimit(0, 0);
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
        assertEq(USDC.balanceOf(GUARDIAN), 30e6, "removed amount paid to the market owner");

        executeTimelocked(abi.encodeCall(WithdrawalController.unpauseClaim, (1)));
        skip(WINDOW);
        controller.release(1);
        assertEq(USDC.balanceOf(RECIPIENT), 20e6, "claim releases only the adjusted entitlement");
    }

    function test_reduceClaim_ToZeroCancels() public {
        vm.prank(GUARDIAN);
        controller.lowerRateLimit(0, 0);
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
        controller.lowerRateLimit(0, 0);
        requestAsPerp(RECIPIENT, 50e6);

        vm.prank(GUARDIAN);
        vm.expectRevert(ClaimNotPaused.selector);
        controller.reduceClaim(1, 20e6, bytes32(0));
    }

    function test_reduceClaim_Reverts_NotGuardian() public {
        vm.prank(GUARDIAN);
        controller.lowerRateLimit(0, 0);
        requestAsPerp(RECIPIENT, 50e6);
        vm.prank(GUARDIAN);
        controller.pauseClaim(1);

        vm.prank(RECIPIENT); // a non-owner cannot adjust claims
        vm.expectRevert(NotGuardian.selector);
        controller.reduceClaim(1, 20e6, bytes32(0));
    }

    function test_reduceClaim_Reverts_AmountNotDecreased() public {
        vm.prank(GUARDIAN);
        controller.lowerRateLimit(0, 0);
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
        controller.lowerRateLimit(0, 0);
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
        vm.expectRevert(NotGovernor.selector);
        controller.setChallengeWindow(1 hours);

        vm.prank(GUARDIAN); // the guardian may restrict, never loosen
        vm.expectRevert(NotGovernor.selector);
        controller.setChallengeWindow(1 hours);

        vm.prank(GOVERNOR);
        controller.setChallengeWindow(1 hours);
        assertEq(controller.challengeWindow(), 1 hours);
    }

    function test_increaseChallengeWindow_Reverts_WindowNotIncreased() public {
        vm.prank(GUARDIAN);
        vm.expectRevert(WindowNotIncreased.selector);
        controller.increaseChallengeWindow(WINDOW);
    }

    function test_initialize_Reverts_ZeroWindow() public {
        WithdrawalController fresh = new WithdrawalController();
        vm.expectRevert(ZeroWindow.selector);
        fresh.initialize(address(perp), CAPACITY, REFILL, 0);
    }

    function test_setChallengeWindow_Reverts_ZeroWindow() public {
        vm.prank(GOVERNOR);
        vm.expectRevert(ZeroWindow.selector);
        controller.setChallengeWindow(0);
    }

    /* ROLES & TIMELOCK */

    function test_guardianFunctions_Revert_NotGuardian() public {
        vm.expectRevert(NotGuardian.selector);
        controller.pauseReleases();
        vm.expectRevert(NotGuardian.selector);
        controller.lowerRateLimit(1, 0);
        vm.expectRevert(NotGuardian.selector);
        controller.lowerRateLimit(0, 0);
        vm.expectRevert(NotGuardian.selector);
        controller.increaseChallengeWindow(WINDOW + 1);
    }

    /// @dev The guardian may restrict instantly but must wait out the timelock to reopen: emergency
    /// shutdown is immediate, reopening is delayed and reviewable.
    function test_unpauseReleases_RequiresTimelock() public {
        vm.prank(GUARDIAN);
        controller.pauseReleases();

        vm.prank(GUARDIAN);
        vm.expectRevert(NotGovernor.selector);
        controller.unpauseReleases();

        executeTimelocked(abi.encodeCall(WithdrawalController.unpauseReleases, ()));
        assertFalse(controller.releasesPaused());
    }

    function test_unpauseClaim_RequiresTimelock() public {
        vm.prank(GUARDIAN);
        controller.lowerRateLimit(0, 0);
        requestAsPerp(RECIPIENT, 50e6);
        vm.prank(GUARDIAN);
        controller.pauseClaim(1);

        vm.prank(GUARDIAN);
        vm.expectRevert(NotGovernor.selector);
        controller.unpauseClaim(1);

        executeTimelocked(abi.encodeCall(WithdrawalController.unpauseClaim, (1)));
        (,,,,, bool paused) = controller.claims(1);
        assertFalse(paused);
    }

    /// @dev Guardianship is resolved live from the Perp, so a market ownership transfer moves it.
    function test_guardian_FollowsMarketOwner() public {
        address newOwner = makeAddr("NEW_OWNER");
        vm.store(address(perp), bytes32(uint256(0)), bytes32(uint256(uint160(newOwner))));

        vm.prank(GUARDIAN);
        vm.expectRevert(NotGuardian.selector);
        controller.pauseReleases();

        vm.prank(newOwner);
        controller.pauseReleases();
        assertTrue(controller.releasesPaused());
    }
}
