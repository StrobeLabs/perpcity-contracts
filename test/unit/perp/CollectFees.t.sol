// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../Base.sol";
import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import "src/libraries/Structs.sol";
import {Perp} from "src/Perp.sol";

import {WithdrawalController} from "src/WithdrawalController.sol";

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
    }

    function test_collectCreatorFees_Reverts_Unauthorized() public {
        expectRevert_NotOwner(abi.encodeCall(Perp.collectCreatorFees, (users.feeRecipient)));
    }

    function test_collectProtocolFees_Reverts_UnauthorizedCaller() public {
        vm.expectRevert(Errors.UnauthorizedCaller.selector);
        perp.collectProtocolFees(users.feeRecipient);
    }

    function test_collectCreatorFees() public {
        uint256 feeRecipientBalanceBefore = USDC.balanceOf(users.feeRecipient);

        vm.prank(users.perpOwner);
        perp.collectCreatorFees(users.feeRecipient);

        assertEq(USDC.balanceOf(users.feeRecipient), feeRecipientBalanceBefore + uncollectedCreatorFees);
        uint80 creatorFeesAfter = perp.feeFund().creatorFees;
        assertEq(creatorFeesAfter, 0);
    }

    function test_collectProtocolFees() public {
        uint256 feeRecipientBalanceBefore = USDC.balanceOf(users.feeRecipient);

        vm.prank(users.owner);
        perp.collectProtocolFees(users.feeRecipient);

        assertEq(USDC.balanceOf(users.feeRecipient), feeRecipientBalanceBefore + uncollectedProtocolFees);
        uint80 protocolFeesAfter = perp.feeFund().protocolFees;
        assertEq(protocolFeesAfter, 0);
    }

    function _assertFailedCollection(bool protocol, bool queued) internal {
        WithdrawalController controller = WithdrawalController(perp.withdrawalController());
        if (queued) {
            vm.prank(users.perpOwner);
            controller.pauseReleases();
        }
        bytes32 fundBefore = keccak256(abi.encode(perp.feeFund()));
        uint256 custodyBefore = USDC.balanceOf(address(perp));
        uint256 recipientBefore = USDC.balanceOf(users.feeRecipient);
        uint256 escrowBefore = USDC.balanceOf(address(controller));
        uint256 reservedBefore = controller.totalReserved();
        uint256 nextId = controller.nextClaimId();
        bytes32 rateLimitBefore = _rateLimitHash(controller);
        uint256 amount = protocol ? uncollectedProtocolFees : uncollectedCreatorFees;
        assertGt(amount, 0);
        vm.mockCall(
            USDC,
            abi.encodeWithSignature(
                "transfer(address,uint256)", queued ? address(controller) : users.feeRecipient, amount
            ),
            abi.encode(false)
        );
        vm.expectRevert(SafeTransferLib.TransferFailed.selector);
        _collect(protocol);
        assertEq(keccak256(abi.encode(perp.feeFund())), fundBefore);
        assertEq(USDC.balanceOf(address(perp)), custodyBefore);
        assertEq(USDC.balanceOf(users.feeRecipient), recipientBefore);
        assertEq(USDC.balanceOf(address(controller)), escrowBefore);
        assertEq(controller.totalReserved(), reservedBefore);
        assertEq(controller.nextClaimId(), nextId);
        assertEq(_rateLimitHash(controller), rateLimitBefore);
        (,,,, ClaimStatus status,) = controller.claims(nextId);
        assertEq(uint8(status), uint8(ClaimStatus.None));
        vm.clearMockedCalls();
        _collect(protocol);
        assertEq(protocol ? perp.feeFund().protocolFees : perp.feeFund().creatorFees, 0);
        assertEq(USDC.balanceOf(address(perp)), custodyBefore - amount);
        if (queued) {
            assertEq(controller.totalReserved(), reservedBefore + amount);
            assertEq(controller.nextClaimId(), nextId + 1);
            assertEq(USDC.balanceOf(address(controller)), escrowBefore + amount);
        } else {
            assertEq(USDC.balanceOf(users.feeRecipient), recipientBefore + amount);
        }
    }

    function _collect(bool protocol) internal {
        vm.prank(protocol ? users.owner : users.perpOwner);
        if (protocol) perp.collectProtocolFees(users.feeRecipient);
        else perp.collectCreatorFees(users.feeRecipient);
    }

    function _rateLimitHash(WithdrawalController controller) internal view returns (bytes32) {
        (uint128 capacity, uint128 available, uint128 refill, uint48 updated) = controller.rateLimit();
        return keccak256(abi.encode(capacity, available, refill, updated));
    }

    function test_collectCreatorFees_Reverts_ImmediateTransferFailed() public {
        _assertFailedCollection(false, false);
    }

    function test_collectCreatorFees_Reverts_EscrowTransferFailed() public {
        _assertFailedCollection(false, true);
    }

    function test_collectProtocolFees_Reverts_ImmediateTransferFailed() public {
        _assertFailedCollection(true, false);
    }

    function test_collectProtocolFees_Reverts_EscrowTransferFailed() public {
        _assertFailedCollection(true, true);
    }
}
