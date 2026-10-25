// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import {IPerp} from "src/interfaces/IPerp.sol";
import {IWithdrawalController} from "src/interfaces/IWithdrawalController.sol";
import {USDC} from "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import {Claim, ClaimStatus, WithdrawalConfig} from "src/libraries/Structs.sol";
import {WithdrawalController} from "src/WithdrawalController.sol";

import {Base} from "../../Base.sol";

/// @dev End-to-end payout routing through real market flows: every external USDC payout either consumes the
/// market's instant bucket or escrows in its controller, while position/liquidation state changes always
/// complete.
contract WithdrawalFlowsTest is Base {
    using SafeTransferLib for address;

    /// @dev The margin each withdrawal takes out of taker 1's position.
    uint128 internal constant WITHDRAWAL = 1e6;

    function setUp() public override {
        super.setUp();
        openMaker1();
        openTaker1();
    }

    // Happy paths

    function test_adjustTaker_WithdrawalInstantWithinCapacity() public {
        uint256 balanceBefore = USDC.balanceOf(users.taker1);
        uint256 perpBefore = USDC.balanceOf(address(perp));
        vm.expectEmit(address(controller));
        emit IWithdrawalController.InstantPayout(users.taker1, WITHDRAWAL, openWithdrawalConfig().capacity - WITHDRAWAL);
        _withdrawTakerMargin(WITHDRAWAL);
        assertEq(USDC.balanceOf(address(perp)), perpBefore - WITHDRAWAL);
        assertEq(USDC.balanceOf(address(controller)), 0);

        assertEq(USDC.balanceOf(users.taker1), balanceBefore + WITHDRAWAL, "instant payout wires immediately");
        (, uint128 available,,) = controller.rateLimit();
        assertEq(available, openWithdrawalConfig().capacity - WITHDRAWAL, "instant payout consumed bucket capacity");
    }

    function test_adjustTaker_WithdrawalQueuesWhenBucketEmpty() public {
        _disableInstant();
        uint256 balanceBefore = USDC.balanceOf(users.taker1);
        uint128 totalMarginBefore = perp.solvencyState().totalMargin;
        uint256 perpBefore = USDC.balanceOf(address(perp));
        vm.expectEmit(address(controller));
        emit IWithdrawalController.ClaimCreated(1, users.taker1, WITHDRAWAL);
        _withdrawTakerMargin(WITHDRAWAL);
        assertEq(USDC.balanceOf(address(perp)), perpBefore - WITHDRAWAL);

        assertEq(USDC.balanceOf(users.taker1), balanceBefore, "no instant payout");
        assertEq(USDC.balanceOf(address(controller)), WITHDRAWAL, "escrow holds the payout");
        assertEq(perp.solvencyState().totalMargin, totalMarginBefore - WITHDRAWAL, "escrow left margin accounting");
        (, uint128 currentAmount, address recipient,,,) = controller.claims(1);
        assertEq(currentAmount, WITHDRAWAL);
        assertEq(recipient, users.taker1);
    }

    function test_adjustTaker_FullCloseQueuesWhenBucketEmpty() public {
        _disableInstant();
        uint256 balanceBefore = USDC.balanceOf(users.taker1);
        uint256 perpBefore = USDC.balanceOf(address(perp));
        int256 closeDelta = -int256(perp.positions(posIds.taker1).delta.amount0());

        vm.expectEmit(address(perp));
        emit IPerp.PositionOwnerUpdated(posIds.taker1, users.taker1, address(0));
        vm.prank(users.taker1);
        perp.adjustTaker(adjustTakerParams(posIds.taker1, 0, closeDelta));

        assertEq(perp.positionOwner(posIds.taker1), address(0), "close completes with an empty bucket");
        (uint128 originalAmount, uint128 currentAmount, address recipient,,,) = controller.claims(1);
        assertGt(currentAmount, 0, "final equity creates a positive claim");
        assertEq(originalAmount, currentAmount);
        assertEq(recipient, users.taker1);
        assertEq(controller.nextClaimId(), 2, "one final payout claim");
        assertEq(USDC.balanceOf(users.taker1), balanceBefore, "final equity is not paid instantly");
        assertEq(USDC.balanceOf(address(perp)), perpBefore - currentAmount);
        assertEq(USDC.balanceOf(address(controller)), currentAmount);
        assertEq(controller.totalReserved(), currentAmount);
    }

    function test_collectCreatorFees_RoutesThroughController() public {
        uint256 balanceBefore = USDC.balanceOf(users.feeRecipient);
        _disableInstant();
        uint80 creatorFees = perp.feeFund().creatorFees;
        assertGt(creatorFees, 0, "taker open accrued creator fees");

        uint256 perpBefore = USDC.balanceOf(address(perp));
        vm.expectEmit(address(controller));
        emit IWithdrawalController.ClaimCreated(1, users.feeRecipient, creatorFees);
        vm.expectEmit(address(perp));
        emit IPerp.CreatorFeesCollected(creatorFees, users.feeRecipient);
        vm.prank(users.perpOwner);
        perp.collectCreatorFees(users.feeRecipient);
        assertEq(USDC.balanceOf(address(perp)), perpBefore - creatorFees);
        assertEq(USDC.balanceOf(address(controller)), creatorFees);

        assertEq(USDC.balanceOf(users.feeRecipient), balanceBefore, "fee payout queued, not instant");
        assertEq(perp.feeFund().creatorFees, 0, "fee bucket cleared immediately");
        (, uint128 currentAmount, address recipient,,,) = controller.claims(1);
        assertEq(currentAmount, creatorFees);
        assertEq(recipient, users.feeRecipient);
    }

    /// @dev Historical claims retain their custody and release rights across replacement and disabled routing.
    function test_setWithdrawalController_RotatesWithoutMigratingClaims() public {
        uint256 walletBefore = USDC.balanceOf(users.taker1);
        uint256 perpBefore = USDC.balanceOf(address(perp));
        uint128 marginBefore = perp.solvencyState().totalMargin;
        uint256 ownerBefore = USDC.balanceOf(users.perpOwner);
        WithdrawalController a = controller;
        _disableInstant();
        _withdrawTakerMargin(WITHDRAWAL);
        vm.startPrank(users.perpOwner);
        a.pauseClaim(1);
        a.reduceClaim(1, WITHDRAWAL * 3 / 4, bytes32("A"));
        vm.stopPrank();
        _assertEscrow(a, WITHDRAWAL * 3 / 4, ClaimStatus.Pending, true);
        assertEq(_claim(a).createdAt, block.timestamp);
        bytes32 stateA = _controllerState(a);

        WithdrawalConfig memory config = openWithdrawalConfig();
        config.capacity = WITHDRAWAL / 2;
        config.refillPerSecond = 1;
        config.challengeWindow = a.challengeWindow() * 2;
        WithdrawalController b = new WithdrawalController();
        vm.label(address(b), "controllerB");
        b.initialize(address(perp), config);
        _setController(address(b));
        _withdrawTakerMargin(WITHDRAWAL);
        vm.startPrank(users.perpOwner);
        b.pauseReleases();
        b.pauseClaim(1);
        b.reduceClaim(1, WITHDRAWAL / 2, bytes32("B"));
        vm.stopPrank();
        _assertEscrow(b, WITHDRAWAL / 2, ClaimStatus.Pending, true);
        assertEq(_claim(b).createdAt, block.timestamp);
        bytes32 stateB = _controllerState(b);
        assertEq(_controllerState(a), stateA, "rotation preserves all historical A state");

        _setController(address(0));
        _withdrawTakerMargin(WITHDRAWAL);
        assertEq(USDC.balanceOf(users.taker1), walletBefore + WITHDRAWAL, "disabled routing pays directly");
        assertEq(USDC.balanceOf(address(perp)), perpBefore - 3 * WITHDRAWAL);
        assertEq(perp.solvencyState().totalMargin, marginBefore - 3 * WITHDRAWAL);
        assertEq(_controllerState(a), stateA);
        assertEq(_controllerState(b), stateB);

        config.capacity = 0;
        config.refillPerSecond = 0;
        config.challengeWindow *= 2;
        WithdrawalController c = new WithdrawalController();
        vm.label(address(c), "controllerC");
        c.initialize(address(perp), config);
        _setController(address(c));
        _withdrawTakerMargin(WITHDRAWAL);
        assertEq(USDC.balanceOf(address(perp)), perpBefore - 4 * WITHDRAWAL);
        assertEq(perp.solvencyState().totalMargin, marginBefore - 4 * WITHDRAWAL);
        assertEq(USDC.balanceOf(users.taker1), walletBefore + WITHDRAWAL);
        _assertEscrow(c, WITHDRAWAL, ClaimStatus.Pending, false);
        assertEq(_controllerState(a), stateA);
        assertEq(_controllerState(b), stateB);
        assertEq(a.totalReserved() + b.totalReserved() + c.totalReserved(), 9 * WITHDRAWAL / 4);
        assertEq(
            USDC.balanceOf(address(a)) + USDC.balanceOf(address(b)) + USDC.balanceOf(address(c)), 9 * WITHDRAWAL / 4
        );
        assertEq(USDC.balanceOf(users.perpOwner), ownerBefore + 3 * WITHDRAWAL / 4);

        // A rejected later rotation cannot disturb the active route or any historical escrow.
        vm.prank(address(governor));
        perp.abdicate(perp.setWithdrawalController.selector);
        bytes32 stateC = _controllerState(c);
        vm.expectRevert(Errors.Abdicated.selector);
        vm.prank(address(governor));
        perp.setWithdrawalController(address(a));
        assertEq(perp.withdrawalController(), address(c));
        assertEq(_controllerState(a), stateA);
        assertEq(_controllerState(b), stateB);
        assertEq(_controllerState(c), stateC);

        // Each controller applies its own window; releasing old escrow never touches current custody.
        skip(a.challengeWindow());
        vm.expectRevert(Errors.ClaimIsPaused.selector);
        a.release(1);
        vm.prank(address(governor));
        a.unpauseClaim(1);
        _releaseClaim(a);
        vm.prank(address(governor));
        b.unpauseClaim(1);
        vm.expectRevert(Errors.ReleasesArePaused.selector);
        b.release(1);
        vm.prank(address(governor));
        b.unpauseReleases();
        vm.expectRevert(Errors.ClaimNotReady.selector);
        b.release(1);
        _assertEscrow(c, WITHDRAWAL, ClaimStatus.Pending, false);
        skip(b.challengeWindow() - a.challengeWindow());
        _releaseClaim(b);
        _assertEscrow(c, WITHDRAWAL, ClaimStatus.Pending, false);
        skip(c.challengeWindow() - b.challengeWindow());
        _releaseClaim(c);
        assertEq(USDC.balanceOf(users.taker1), walletBefore + 13 * WITHDRAWAL / 4);
        assertEq(a.totalReserved() + b.totalReserved() + c.totalReserved(), 0);
        assertEq(USDC.balanceOf(address(a)) + USDC.balanceOf(address(b)) + USDC.balanceOf(address(c)), 0);
        assertEq(USDC.balanceOf(address(perp)), perpBefore - 4 * WITHDRAWAL, "release spends escrow only");
    }

    function test_queuedPayout_PreservesRecipientAcrossOwnershipEpochs() public {
        _disableInstant();
        uint256 recipientBefore = USDC.balanceOf(users.taker1);
        _withdrawTakerMargin(WITHDRAWAL);
        Claim memory expected = _claim(controller);
        _setController(address(0));

        // The old holder's vested claim survives a funded takeover by another position owner.
        moveIndexAndSettle(perp, INITIAL_INDEX / 2, 1 days);
        assertTrue(perp.previewPosition(posIds.taker1).backstoppable);
        uint256 payerBefore = USDC.balanceOf(users.backstopper);
        vm.expectEmit(address(perp));
        emit IPerp.PositionOwnerUpdated(posIds.taker1, users.taker1, users.positionRecipient);
        vm.prank(users.backstopper);
        perp.backstopTaker(posIds.taker1, BACKSTOP_MARGIN, users.positionRecipient, EXPIRE_AFTER);
        assertEq(perp.positionOwner(posIds.taker1), users.positionRecipient);
        assertEq(USDC.balanceOf(users.backstopper), payerBefore - BACKSTOP_MARGIN);
        vm.expectRevert(Errors.UnauthorizedCaller.selector);
        vm.prank(users.taker1);
        perp.adjustTaker(takerMarginParams(posIds.taker1, 1));
        assertEq(abi.encode(_claim(controller)), abi.encode(expected));

        uint256 oldOwnerBefore = USDC.balanceOf(users.perpOwner);
        vm.startPrank(users.perpOwner);
        controller.pauseClaim(1);
        controller.reduceClaim(1, WITHDRAWAL * 3 / 4, bytes32("first owner"));
        vm.stopPrank();
        assertEq(USDC.balanceOf(users.perpOwner), oldOwnerBefore + WITHDRAWAL / 4);

        address nextOwner = makeAddr("nextMarketOwner");
        address nextGovernor = makeAddr("nextMarketGovernor");
        vm.prank(users.perpOwner);
        perp.transferOwnership(nextOwner);
        vm.prank(address(governor));
        perp.setGovernor(nextGovernor);

        bytes32 beforeRejected = _controllerState(controller);
        vm.expectRevert(Errors.NotGuardian.selector);
        vm.prank(users.perpOwner);
        controller.reduceClaim(1, WITHDRAWAL / 2, bytes32("stale owner"));
        vm.expectRevert(Errors.NotGovernor.selector);
        vm.prank(address(governor));
        controller.unpauseClaim(1);
        assertEq(_controllerState(controller), beforeRejected, "stale roles cannot alter vested claims");

        uint256 nextOwnerBefore = USDC.balanceOf(nextOwner);
        vm.expectEmit(address(controller));
        emit IWithdrawalController.ClaimReduced(
            1, WITHDRAWAL * 3 / 4, WITHDRAWAL / 2, bytes32("second owner"), nextOwner
        );
        vm.prank(nextOwner);
        controller.reduceClaim(1, WITHDRAWAL / 2, bytes32("second owner"));
        assertEq(USDC.balanceOf(nextOwner), nextOwnerBefore + WITHDRAWAL / 4);
        assertEq(USDC.balanceOf(users.perpOwner), oldOwnerBefore + WITHDRAWAL / 4);

        vm.prank(nextGovernor);
        controller.unpauseClaim(1);
        expected.currentAmount = WITHDRAWAL / 2;
        assertEq(abi.encode(_claim(controller)), abi.encode(expected));
        uint256 strangerBefore = USDC.balanceOf(users.attacker);
        uint256 newHolderBefore = USDC.balanceOf(users.positionRecipient);
        vm.expectEmit(address(controller));
        emit IWithdrawalController.ClaimReleased(1, users.taker1, WITHDRAWAL / 2);
        vm.prank(users.attacker);
        controller.release(1);
        expected.status = ClaimStatus.Completed;
        assertEq(abi.encode(_claim(controller)), abi.encode(expected));
        assertEq(USDC.balanceOf(users.attacker), strangerBefore);
        assertEq(USDC.balanceOf(users.positionRecipient), newHolderBefore);
        assertEq(USDC.balanceOf(users.taker1), recipientBefore + WITHDRAWAL / 2);
        assertEq(
            USDC.balanceOf(users.perpOwner) - oldOwnerBefore + USDC.balanceOf(nextOwner) - nextOwnerBefore
                + USDC.balanceOf(users.taker1) - recipientBefore,
            expected.originalAmount,
            "successive owner reductions and final recipient payout partition the original claim"
        );
        assertEq(controller.totalReserved(), 0);
        assertEq(USDC.balanceOf(address(controller)), 0);
    }

    // Helpers

    function _setController(address next) internal {
        vm.expectEmit(address(perp));
        emit IPerp.SetWithdrawalController(next);
        vm.prank(address(governor));
        perp.setWithdrawalController(next);
        assertEq(perp.withdrawalController(), next);
    }

    function _assertEscrow(WithdrawalController escrow, uint256 reserved, ClaimStatus status, bool expectedPaused)
        internal
        view
    {
        assertEq(escrow.totalReserved(), reserved);
        assertEq(USDC.balanceOf(address(escrow)), reserved);
        (uint128 original, uint128 current, address recipient,, ClaimStatus actualStatus, bool paused) =
            escrow.claims(1);
        assertEq(original, WITHDRAWAL);
        if (status == ClaimStatus.Pending) assertEq(current, reserved);
        assertEq(recipient, users.taker1);
        assertEq(uint8(actualStatus), uint8(status));
        assertEq(paused, expectedPaused);
    }

    function _releaseClaim(WithdrawalController escrow) internal {
        uint256 wallet = USDC.balanceOf(users.taker1);
        uint128 amount = _claim(escrow).currentAmount;
        vm.expectEmit(address(escrow));
        emit IWithdrawalController.ClaimReleased(1, users.taker1, amount);
        escrow.release(1);
        _assertEscrow(escrow, 0, ClaimStatus.Completed, false);
        assertEq(_claim(escrow).currentAmount, amount, "completion preserves the final claim amount");
        assertEq(USDC.balanceOf(users.taker1), wallet + amount);
        vm.expectRevert(Errors.ClaimNotPending.selector);
        escrow.release(1);
        assertEq(USDC.balanceOf(users.taker1), wallet + amount);
    }

    function _claim(WithdrawalController escrow) internal view returns (Claim memory claim) {
        (claim.originalAmount, claim.currentAmount, claim.recipient, claim.createdAt, claim.status, claim.paused) =
            escrow.claims(1);
    }

    function _controllerState(WithdrawalController escrow) internal view returns (bytes32) {
        (uint128 capacity, uint128 available, uint128 refill, uint48 updatedAt) = escrow.rateLimit();
        return keccak256(
            abi.encode(
                escrow.perp(),
                escrow.challengeWindow(),
                escrow.releasesPaused(),
                capacity,
                available,
                refill,
                updatedAt,
                escrow.nextClaimId(),
                escrow.totalReserved(),
                _claim(escrow),
                USDC.balanceOf(address(escrow))
            )
        );
    }

    function _disableInstant() internal {
        vm.prank(users.perpOwner);
        controller.lowerRateLimit(0, 0);
    }

    function _withdrawTakerMargin(uint128 amount) internal {
        vm.prank(users.taker1);
        perp.adjustTaker(takerMarginParams(posIds.taker1, -int128(amount)));
    }
}
