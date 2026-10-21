// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {WithdrawalController} from "src/WithdrawalController.sol";
import {IPerp} from "src/interfaces/IPerp.sol";
import {Base} from "../../Base.sol";
import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import "src/libraries/Constants.sol";

import "src/libraries/Structs.sol";
import {Perp} from "src/Perp.sol";

contract CollectFeesTest is Base {
    using SafeTransferLib for address;

    uint256 internal uncollectedCreatorFees;
    uint256 internal uncollectedProtocolFees;

    function setUp() public override {
        super.setUp();
        openMaker1();
        openTaker1();

        FeeFund memory feeFund = perp.feeFund();
        uncollectedCreatorFees = feeFund.creatorFees;
        uncollectedProtocolFees = feeFund.protocolFees;
        assertGt(uncollectedCreatorFees, 0);
        assertGt(uncollectedProtocolFees, 0);
    }

    // Reverts

    function test_collectCreatorFees_Reverts_Unauthorized() public {
        expectRevert_NotOwner(abi.encodeCall(Perp.collectCreatorFees, (users.feeRecipient)));
    }

    function test_collectProtocolFees_Reverts_UnauthorizedCaller() public {
        expectRevert_UnauthorizedCaller(abi.encodeCall(perp.collectProtocolFees, (users.feeRecipient)));
    }

    // Happy paths

    function test_collectCreatorFees() public {
        uint256 feeRecipientBalanceBefore = USDC.balanceOf(users.feeRecipient);

        uint256 marketBefore = USDC.balanceOf(address(perp));
        FeeFund memory expectedFund = perp.feeFund();
        SolvencyState memory expectedSolvency = perp.solvencyState();
        expectedFund.creatorFees = 0;
        vm.expectEmit(address(perp));
        emit IPerp.CreatorFeesCollected(uncollectedCreatorFees, users.feeRecipient);
        vm.prank(users.perpOwner);
        perp.collectCreatorFees(users.feeRecipient);

        assertEq(USDC.balanceOf(users.feeRecipient), feeRecipientBalanceBefore + uncollectedCreatorFees);
        assertEq(USDC.balanceOf(address(perp)), marketBefore - uncollectedCreatorFees);
        assertEq(abi.encode(perp.feeFund()), abi.encode(expectedFund));
        assertEq(abi.encode(perp.solvencyState()), abi.encode(expectedSolvency));
    }

    function test_collectProtocolFees() public {
        uint256 feeRecipientBalanceBefore = USDC.balanceOf(users.feeRecipient);

        uint256 marketBefore = USDC.balanceOf(address(perp));
        FeeFund memory expectedFund = perp.feeFund();
        SolvencyState memory expectedSolvency = perp.solvencyState();
        expectedFund.protocolFees = 0;
        vm.expectEmit(address(perp));
        emit IPerp.ProtocolFeesCollected(uncollectedProtocolFees, users.feeRecipient);
        vm.prank(users.owner);
        perp.collectProtocolFees(users.feeRecipient);

        assertEq(USDC.balanceOf(users.feeRecipient), feeRecipientBalanceBefore + uncollectedProtocolFees);
        assertEq(USDC.balanceOf(address(perp)), marketBefore - uncollectedProtocolFees);
        assertEq(abi.encode(perp.feeFund()), abi.encode(expectedFund));
        assertEq(abi.encode(perp.solvencyState()), abi.encode(expectedSolvency));
    }

    function test_collectCreatorFees_ZeroPayoutDoesNotRequestEscrow() public {
        vm.prank(users.perpOwner);
        perp.collectCreatorFees(users.feeRecipient);
        WithdrawalController controller = WithdrawalController(perp.withdrawalController());
        vm.startPrank(users.perpOwner);
        controller.lowerRateLimit(0, 0);
        controller.pauseReleases();
        vm.stopPrank();
        uint256 next = controller.nextClaimId();
        uint256 reserved = controller.totalReserved();
        uint256 market = USDC.balanceOf(address(perp));
        uint256 recipient = USDC.balanceOf(users.feeRecipient);
        uint256 escrow = USDC.balanceOf(address(controller));
        vm.expectCall(
            address(controller), abi.encodeCall(controller.requestPayout, (users.feeRecipient, uint128(0))), 0
        );
        vm.expectEmit(address(perp));
        emit IPerp.CreatorFeesCollected(0, users.feeRecipient);
        vm.prank(users.perpOwner);
        perp.collectCreatorFees(users.feeRecipient);
        assertEq(controller.nextClaimId(), next);
        assertEq(controller.totalReserved(), reserved);
        assertEq(USDC.balanceOf(address(perp)), market);
        assertEq(USDC.balanceOf(users.feeRecipient), recipient);
        assertEq(USDC.balanceOf(address(controller)), escrow);
    }
}
