// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import {IPerp} from "src/interfaces/IPerp.sol";
import {IWithdrawalController} from "src/interfaces/IWithdrawalController.sol";
import {USDC} from "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import {ClaimStatus, WithdrawalConfig} from "src/libraries/Structs.sol";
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
        WithdrawalController a = controller;
        _disableInstant();
        _withdrawTakerMargin(WITHDRAWAL);
        _assertEscrow(a, WITHDRAWAL, ClaimStatus.Pending);

        WithdrawalConfig memory config = openWithdrawalConfig();
        config.capacity = 0;
        config.refillPerSecond = 0;
        config.challengeWindow = a.challengeWindow() * 2;
        WithdrawalController b = new WithdrawalController();
        vm.label(address(b), "controllerB");
        b.initialize(address(perp), config);
        _setController(address(b));
        _withdrawTakerMargin(WITHDRAWAL);
        _assertEscrow(a, WITHDRAWAL, ClaimStatus.Pending);
        _assertEscrow(b, WITHDRAWAL, ClaimStatus.Pending);

        _setController(address(0));
        _withdrawTakerMargin(WITHDRAWAL);
        assertEq(USDC.balanceOf(users.taker1), walletBefore + WITHDRAWAL, "disabled routing pays directly");
        assertEq(USDC.balanceOf(address(perp)), perpBefore - 3 * WITHDRAWAL);
        assertEq(perp.solvencyState().totalMargin, marginBefore - 3 * WITHDRAWAL);
        _assertEscrow(a, WITHDRAWAL, ClaimStatus.Pending);
        _assertEscrow(b, WITHDRAWAL, ClaimStatus.Pending);

        config.challengeWindow *= 2;
        WithdrawalController c = new WithdrawalController();
        vm.label(address(c), "controllerC");
        c.initialize(address(perp), config);
        _setController(address(c));
        _withdrawTakerMargin(WITHDRAWAL);
        assertEq(USDC.balanceOf(address(perp)), perpBefore - 4 * WITHDRAWAL);
        assertEq(perp.solvencyState().totalMargin, marginBefore - 4 * WITHDRAWAL);
        assertEq(USDC.balanceOf(users.taker1), walletBefore + WITHDRAWAL);
        _assertEscrow(c, WITHDRAWAL, ClaimStatus.Pending);

        // Each controller applies its own window; releasing old escrow never touches current custody.
        skip(a.challengeWindow());
        _releaseClaim(a);
        vm.expectRevert(Errors.ClaimNotReady.selector);
        b.release(1);
        _assertEscrow(c, WITHDRAWAL, ClaimStatus.Pending);
        skip(b.challengeWindow() - a.challengeWindow());
        _releaseClaim(b);
        _assertEscrow(c, WITHDRAWAL, ClaimStatus.Pending);
        skip(c.challengeWindow() - b.challengeWindow());
        _releaseClaim(c);
        assertEq(USDC.balanceOf(users.taker1), walletBefore + 4 * WITHDRAWAL);
        assertEq(USDC.balanceOf(address(perp)), perpBefore - 4 * WITHDRAWAL, "release spends escrow only");
    }

    // Helpers

    function _setController(address next) internal {
        vm.expectEmit(address(perp));
        emit IPerp.SetWithdrawalController(next);
        vm.prank(address(governor));
        perp.setWithdrawalController(next);
        assertEq(perp.withdrawalController(), next);
    }

    function _assertEscrow(WithdrawalController escrow, uint256 reserved, ClaimStatus status) internal view {
        assertEq(escrow.totalReserved(), reserved);
        assertEq(USDC.balanceOf(address(escrow)), reserved);
        (uint128 original, uint128 current, address recipient,, ClaimStatus actualStatus, bool paused) =
            escrow.claims(1);
        assertEq(original, WITHDRAWAL);
        assertEq(current, WITHDRAWAL);
        assertEq(recipient, users.taker1);
        assertEq(uint8(actualStatus), uint8(status));
        assertFalse(paused);
    }

    function _releaseClaim(WithdrawalController escrow) internal {
        uint256 wallet = USDC.balanceOf(users.taker1);
        vm.expectEmit(address(escrow));
        emit IWithdrawalController.ClaimReleased(1, users.taker1, WITHDRAWAL);
        escrow.release(1);
        _assertEscrow(escrow, 0, ClaimStatus.Completed);
        assertEq(USDC.balanceOf(users.taker1), wallet + WITHDRAWAL);
        vm.expectRevert(Errors.ClaimNotPending.selector);
        escrow.release(1);
        assertEq(USDC.balanceOf(users.taker1), wallet + WITHDRAWAL);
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
