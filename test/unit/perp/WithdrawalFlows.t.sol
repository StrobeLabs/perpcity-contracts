// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IWithdrawalController} from "src/interfaces/IWithdrawalController.sol";
import {IPerp} from "src/interfaces/IPerp.sol";
import {Base} from "../../Base.sol";
import {Perp} from "src/Perp.sol";
import {WithdrawalController} from "src/WithdrawalController.sol";
import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import "src/libraries/Constants.sol";

import "src/libraries/Structs.sol";

/// @dev End-to-end payout routing through real market flows: every external USDC payout either consumes the
/// market's instant bucket or escrows in its controller, while position/liquidation state changes always
/// complete. Markets with the default (unlimited) configuration behave exactly as before.
contract WithdrawalFlowsTest is Base {
    using SafeTransferLib for address;

    uint128 internal constant CAPACITY = 50e6;

    WithdrawalController internal controller;

    /* GUARDIAN ADJUSTMENT & ROTATION */

    function setUp() public override {
        super.setUp();

        perp = createPerp(
            modules, WithdrawalConfig({capacity: CAPACITY, refillPerSecond: 0, challengeWindow: CHALLENGE_WINDOW})
        );
        controller = WithdrawalController(perp.withdrawalController());

        openMaker1();
        openTaker1();
    }

    // Reverts

    function test_setWithdrawalController_Reverts_NotGovernor() public {
        // the owner restricts, the governor rotates
        expectRevert_NotGovernor(abi.encodeCall(Perp.setWithdrawalController, (address(1))));
    }

    // Happy paths

    function test_withdrawal_InstantWithinCapacity() public {
        uint256 balanceBefore = USDC.balanceOf(users.taker1);
        uint256 marketBefore = USDC.balanceOf(address(perp));
        vm.expectEmit(address(controller));
        emit IWithdrawalController.InstantPayout(users.taker1, 1e6, CAPACITY - 1e6);
        withdrawTakerMargin(-1e6);
        assertEq(USDC.balanceOf(address(perp)), marketBefore - 1e6);
        assertEq(USDC.balanceOf(address(controller)), 0);

        assertEq(USDC.balanceOf(users.taker1), balanceBefore + 1e6, "instant payout wires immediately");
        (, uint128 available,,) = controller.rateLimit();
        assertEq(available, CAPACITY - 1e6, "instant payout consumed bucket capacity");
    }

    function test_withdrawal_QueuesWhenBucketEmpty() public {
        disableInstant();
        uint256 balanceBefore = USDC.balanceOf(users.taker1);
        uint128 totalMarginBefore = perp.solvencyState().totalMargin;
        uint256 marketBefore = USDC.balanceOf(address(perp));
        vm.expectEmit(address(controller));
        emit IWithdrawalController.ClaimCreated(1, users.taker1, 1e6);
        withdrawTakerMargin(-1e6);
        assertEq(USDC.balanceOf(address(perp)), marketBefore - 1e6);

        assertEq(USDC.balanceOf(users.taker1), balanceBefore, "no instant payout");
        assertEq(USDC.balanceOf(address(controller)), 1e6, "escrow holds the payout");
        assertEq(perp.solvencyState().totalMargin, totalMarginBefore - 1e6, "escrow left margin accounting");
        (, uint128 currentAmount, address recipient,,,) = controller.claims(1);
        assertEq(currentAmount, 1e6);
        assertEq(recipient, users.taker1);
    }

    function test_feeCollection_RoutesThroughController() public {
        uint256 balanceBefore = USDC.balanceOf(users.feeRecipient);
        disableInstant();
        uint80 creatorFees = perp.feeFund().creatorFees;
        assertGt(creatorFees, 0, "taker open accrued creator fees");

        uint256 marketBefore = USDC.balanceOf(address(perp));
        vm.expectEmit(address(controller));
        emit IWithdrawalController.ClaimCreated(1, users.feeRecipient, creatorFees);
        vm.expectEmit(address(perp));
        emit IPerp.CreatorFeesCollected(creatorFees, users.feeRecipient);
        vm.prank(users.perpOwner);
        perp.collectCreatorFees(users.feeRecipient);
        assertEq(USDC.balanceOf(address(perp)), marketBefore - creatorFees);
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
        disableInstant();
        withdrawTakerMargin(-1e6); // claim 1 escrowed in the original controller
        WithdrawalController oldController = controller;

        WithdrawalController fresh = new WithdrawalController();
        fresh.initialize(
            address(perp), WithdrawalConfig({capacity: CAPACITY, refillPerSecond: 0, challengeWindow: CHALLENGE_WINDOW})
        );
        vm.expectEmit(address(perp));
        emit IPerp.SetWithdrawalController(address(fresh));
        vm.prank(address(marketGovernor));
        perp.setWithdrawalController(address(fresh));

        assertEq(perp.withdrawalController(), address(fresh));
        withdrawTakerMargin(-1e6); // new payout consumes the NEW controller's bucket
        (, uint128 available,,) = fresh.rateLimit();
        assertEq(available, CAPACITY - 1e6, "new payouts route through the replacement");

        assertEq(oldController.totalReserved(), 1e6);
        assertEq(USDC.balanceOf(address(oldController)), 1e6);
    }

    // Helpers

    function disableInstant() internal {
        vm.prank(users.perpOwner);
        controller.lowerRateLimit(0, 0);
    }

    function withdrawTakerMargin(int128 marginDelta) internal {
        vm.prank(users.taker1);
        perp.adjustTaker(takerMarginParams(posIds.taker1, marginDelta));
    }
}
