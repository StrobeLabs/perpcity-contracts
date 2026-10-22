// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import {IPerp} from "src/interfaces/IPerp.sol";
import {IWithdrawalController} from "src/interfaces/IWithdrawalController.sol";
import {USDC} from "src/libraries/Constants.sol";
import {Perp} from "src/Perp.sol";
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

    // Reverts

    function test_setWithdrawalController_Reverts_NotGovernor() public {
        // the owner restricts, the governor rotates
        expectRevert_NotGovernor(abi.encodeCall(Perp.setWithdrawalController, (address(1))));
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

    /// @dev Controller rotation: new payouts route through the replacement, while the old controller keeps
    /// custody of its pending claims and stays releasable - no claim migration.
    function test_setWithdrawalController_RotatesWithoutMigratingClaims() public {
        _disableInstant();
        _withdrawTakerMargin(WITHDRAWAL); // claim 1 escrowed in the original controller
        WithdrawalController oldController = controller;

        WithdrawalController fresh = new WithdrawalController();
        vm.label(address(fresh), "freshController");
        fresh.initialize(address(perp), openWithdrawalConfig());
        vm.expectEmit(address(perp));
        emit IPerp.SetWithdrawalController(address(fresh));
        vm.prank(address(governor));
        perp.setWithdrawalController(address(fresh));

        assertEq(perp.withdrawalController(), address(fresh));
        _withdrawTakerMargin(WITHDRAWAL); // new payout consumes the NEW controller's bucket
        (, uint128 available,,) = fresh.rateLimit();
        assertEq(available, openWithdrawalConfig().capacity - WITHDRAWAL, "new payouts route through the replacement");

        assertEq(oldController.totalReserved(), WITHDRAWAL);
        assertEq(USDC.balanceOf(address(oldController)), WITHDRAWAL);
    }

    // Helpers

    function _disableInstant() internal {
        vm.prank(users.perpOwner);
        controller.lowerRateLimit(0, 0);
    }

    function _withdrawTakerMargin(uint128 amount) internal {
        vm.prank(users.taker1);
        perp.adjustTaker(takerMarginParams(posIds.taker1, -int128(amount)));
    }
}
