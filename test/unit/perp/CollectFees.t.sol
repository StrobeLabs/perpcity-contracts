// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import {Ownable} from "solady/src/auth/Ownable.sol";
import {IPerp} from "src/interfaces/IPerp.sol";
import {IWithdrawalController} from "src/interfaces/IWithdrawalController.sol";
import {USDC} from "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import {FeeFund, SolvencyState} from "src/libraries/Structs.sol";
import {Perp} from "src/Perp.sol";

import {Base} from "../../Base.sol";
import {FeeCollectionController} from "../../mocks/WithdrawalController.sol";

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

    function test_collectCreatorFees_Reverts_NotOwner() public {
        expectRevert_NotOwner(abi.encodeCall(Perp.collectCreatorFees, (users.feeRecipient)));
    }

    function test_collectProtocolFees_Reverts_UnauthorizedCaller() public {
        expectRevert_UnauthorizedCaller(abi.encodeCall(perp.collectProtocolFees, (users.feeRecipient)));
    }

    // Happy paths

    function test_collectCreatorFees_NewOwnerCollectsHistoricalAccrual() public {
        vm.prank(users.owner);
        fees.setSwapFees(0, 0);
        vm.prank(users.perpOwner);
        perp.transferOwnership(users.positionRecipient);
        vm.prank(users.perpOwner);
        vm.expectRevert(Ownable.Unauthorized.selector);
        perp.collectCreatorFees(users.feeRecipient);

        uint256 feeRecipientBalanceBefore = USDC.balanceOf(users.feeRecipient);

        uint256 perpBefore = USDC.balanceOf(address(perp));
        FeeFund memory expectedFund = perp.feeFund();
        SolvencyState memory expectedSolvency = perp.solvencyState();
        expectedFund.creatorFees = 0;
        vm.expectEmit(address(perp));
        emit IPerp.CreatorFeesCollected(uncollectedCreatorFees, users.feeRecipient);
        vm.prank(users.positionRecipient);
        perp.collectCreatorFees(users.feeRecipient);

        assertEq(USDC.balanceOf(users.feeRecipient), feeRecipientBalanceBefore + uncollectedCreatorFees);
        assertEq(USDC.balanceOf(address(perp)), perpBefore - uncollectedCreatorFees);
        assertEq(abi.encode(perp.feeFund()), abi.encode(expectedFund));
        assertEq(abi.encode(perp.solvencyState()), abi.encode(expectedSolvency));
    }

    function test_collectProtocolFees_CurrentAuthorityAcrossOwnershipEpochs() public {
        vm.prank(users.owner);
        protocolFeeManager.transferOwnership(users.perpOwner);
        _assertProtocolCollectionRejected(users.owner);
        _assertProtocolCollection(users.perpOwner);

        openTaker2();
        assertGt(perp.feeFund().protocolFees, 0);
        vm.prank(users.positionRecipient);
        protocolFeeManager.requestOwnershipHandover();
        _assertProtocolCollectionRejected(users.positionRecipient);
        vm.prank(users.perpOwner);
        protocolFeeManager.completeOwnershipHandover(users.positionRecipient);
        _assertProtocolCollectionRejected(users.perpOwner);
        vm.prank(users.positionRecipient);
        protocolFeeManager.setProtocolFee(0);
        perp.syncProtocolFee();
        _assertProtocolCollection(users.positionRecipient);

        vm.prank(users.positionRecipient);
        protocolFeeManager.setProtocolFee(PROTOCOL_FEE);
        perp.syncProtocolFee();
        vm.prank(users.taker1);
        perp.adjustTaker(adjustTakerParams(posIds.taker1, 0, -TAKER_1_PERP_DELTA / 10));
        assertGt(perp.feeFund().protocolFees, 0);
        bytes memory feesBefore = abi.encode(perp.feeFund());
        uint256 custodyBefore = USDC.balanceOf(address(perp));
        vm.prank(users.positionRecipient);
        protocolFeeManager.renounceOwnership();
        _assertProtocolCollectionRejected(users.owner);
        _assertProtocolCollectionRejected(users.perpOwner);
        _assertProtocolCollectionRejected(users.positionRecipient);
        assertEq(abi.encode(perp.feeFund()), feesBefore);
        assertEq(USDC.balanceOf(address(perp)), custodyBefore);
    }

    function test_collectProtocolFees_FundsEscrowForHistoricalLiability() public {
        vm.prank(users.perpOwner);
        controller.lowerRateLimit(0, 0);
        vm.prank(users.owner);
        protocolFeeManager.transferOwnership(users.positionRecipient);
        uint256 walletBefore = USDC.balanceOf(users.feeRecipient);
        uint256 custodyBefore = USDC.balanceOf(address(perp));
        uint256 escrowBefore = USDC.balanceOf(address(controller));
        uint256 reservedBefore = controller.totalReserved();
        uint256 claimId = controller.nextClaimId();
        FeeFund memory expectedFund = perp.feeFund();
        expectedFund.protocolFees = 0;
        SolvencyState memory solvencyBefore = perp.solvencyState();

        vm.expectEmit(address(controller));
        emit IWithdrawalController.ClaimCreated(claimId, users.feeRecipient, uint128(uncollectedProtocolFees));
        vm.expectEmit(address(perp));
        emit IPerp.ProtocolFeesCollected(uncollectedProtocolFees, users.feeRecipient);
        vm.prank(users.positionRecipient);
        perp.collectProtocolFees(users.feeRecipient);

        assertEq(USDC.balanceOf(users.feeRecipient), walletBefore);
        assertEq(USDC.balanceOf(address(perp)), custodyBefore - uncollectedProtocolFees);
        assertEq(USDC.balanceOf(address(controller)), escrowBefore + uncollectedProtocolFees);
        assertEq(controller.totalReserved(), reservedBefore + uncollectedProtocolFees);
        assertEq(controller.nextClaimId(), claimId + 1);
        (uint128 original, uint128 current, address recipient,,,) = controller.claims(claimId);
        assertEq(original, uncollectedProtocolFees);
        assertEq(current, uncollectedProtocolFees);
        assertEq(recipient, users.feeRecipient);
        assertEq(abi.encode(perp.feeFund()), abi.encode(expectedFund));
        assertEq(abi.encode(perp.solvencyState()), abi.encode(solvencyBefore));
    }

    function test_collectCreatorFees_NestedCollectionCannotDuplicateLiability() public {
        _assertNestedCollection(false);
    }

    function test_collectProtocolFees_NestedCollectionCannotDuplicateLiability() public {
        _assertNestedCollection(true);
    }

    function test_collectCreatorFees_RevertingPayoutRestoresLiabilityAndCustody() public {
        _assertPayoutFailure(false);
    }

    function test_collectProtocolFees_RevertingPayoutRestoresLiabilityAndCustody() public {
        _assertPayoutFailure(true);
    }

    function test_collectCreatorFees_ZeroPayoutDoesNotRequestEscrow() public {
        vm.prank(users.perpOwner);
        perp.collectCreatorFees(users.feeRecipient);
        vm.startPrank(users.perpOwner);
        controller.lowerRateLimit(0, 0);
        controller.pauseReleases();
        vm.stopPrank();
        uint256 next = controller.nextClaimId();
        uint256 reserved = controller.totalReserved();
        uint256 perpBalance = USDC.balanceOf(address(perp));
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
        assertEq(USDC.balanceOf(address(perp)), perpBalance);
        assertEq(USDC.balanceOf(users.feeRecipient), recipient);
        assertEq(USDC.balanceOf(address(controller)), escrow);
    }

    // Helpers

    function _assertProtocolCollectionRejected(address caller) internal {
        vm.prank(caller);
        vm.expectRevert(Errors.UnauthorizedCaller.selector);
        perp.collectProtocolFees(users.feeRecipient);
    }

    function _assertProtocolCollection(address caller) internal {
        FeeFund memory expectedFund = perp.feeFund();
        uint256 amount = expectedFund.protocolFees;
        assertGt(amount, 0);
        expectedFund.protocolFees = 0;
        SolvencyState memory solvencyBefore = perp.solvencyState();
        uint256 walletBefore = USDC.balanceOf(users.feeRecipient);
        uint256 custodyBefore = USDC.balanceOf(address(perp));
        vm.expectEmit(address(perp));
        emit IPerp.ProtocolFeesCollected(amount, users.feeRecipient);
        vm.prank(caller);
        perp.collectProtocolFees(users.feeRecipient);
        assertEq(USDC.balanceOf(users.feeRecipient), walletBefore + amount);
        assertEq(USDC.balanceOf(address(perp)), custodyBefore - amount);
        assertEq(abi.encode(perp.feeFund()), abi.encode(expectedFund));
        assertEq(abi.encode(perp.solvencyState()), abi.encode(solvencyBefore));
    }

    function _assertNestedCollection(bool protocol) internal {
        FeeCollectionController callback = new FeeCollectionController(perp, protocol);
        vm.label(address(callback), "feeCollectionController");
        vm.prank(address(governor));
        perp.setWithdrawalController(address(callback));
        if (protocol) {
            vm.prank(users.owner);
            protocolFeeManager.transferOwnership(address(callback));
        } else {
            vm.prank(users.perpOwner);
            perp.transferOwnership(address(callback));
        }
        FeeFund memory expectedFund = perp.feeFund();
        SolvencyState memory solvencyBefore = perp.solvencyState();
        uint256 amount = protocol ? expectedFund.protocolFees : expectedFund.creatorFees;
        uint256 walletBefore = USDC.balanceOf(users.feeRecipient);
        uint256 custodyBefore = USDC.balanceOf(address(perp));
        callback.collect(users.feeRecipient);
        if (protocol) expectedFund.protocolFees = 0;
        else expectedFund.creatorFees = 0;
        assertEq(USDC.balanceOf(users.feeRecipient), walletBefore + amount);
        assertEq(USDC.balanceOf(address(perp)), custodyBefore - amount);
        assertEq(abi.encode(perp.feeFund()), abi.encode(expectedFund));
        assertEq(abi.encode(perp.solvencyState()), abi.encode(solvencyBefore));
        assertEq(USDC.balanceOf(address(callback)), 0);
    }

    function _assertPayoutFailure(bool protocol) internal {
        vm.prank(users.perpOwner);
        controller.lowerRateLimit(0, 0);
        FeeFund memory fundBefore = perp.feeFund();
        SolvencyState memory solvencyBefore = perp.solvencyState();
        uint256 amount = protocol ? fundBefore.protocolFees : fundBefore.creatorFees;
        uint256 claimId = controller.nextClaimId();
        uint256 reservedBefore = controller.totalReserved();
        uint256 escrowBefore = USDC.balanceOf(address(controller));
        uint256 custodyBefore = USDC.balanceOf(address(perp));
        uint256 walletBefore = USDC.balanceOf(users.feeRecipient);
        vm.mockCallRevert(
            USDC, abi.encodeWithSignature("transfer(address,uint256)", address(controller), amount), bytes("")
        );
        vm.expectRevert(SafeTransferLib.TransferFailed.selector);
        vm.prank(protocol ? users.owner : users.perpOwner);
        if (protocol) perp.collectProtocolFees(users.feeRecipient);
        else perp.collectCreatorFees(users.feeRecipient);
        assertEq(abi.encode(perp.feeFund()), abi.encode(fundBefore));
        assertEq(abi.encode(perp.solvencyState()), abi.encode(solvencyBefore));
        assertEq(USDC.balanceOf(address(perp)), custodyBefore);
        assertEq(USDC.balanceOf(users.feeRecipient), walletBefore);
        assertEq(USDC.balanceOf(address(controller)), escrowBefore);
        assertEq(controller.totalReserved(), reservedBefore);
        assertEq(controller.nextClaimId(), claimId);
        (, uint128 current,,,,) = controller.claims(claimId);
        assertEq(current, 0, "failed funding cannot leave an unbacked claim");
        vm.clearMockedCalls();

        vm.prank(protocol ? users.owner : users.perpOwner);
        if (protocol) perp.collectProtocolFees(users.feeRecipient);
        else perp.collectCreatorFees(users.feeRecipient);
        assertEq(controller.nextClaimId(), claimId + 1, "retry uses the original claim id once");
        assertEq(controller.totalReserved(), reservedBefore + amount);
        assertEq(USDC.balanceOf(address(controller)), escrowBefore + amount);
        assertEq(USDC.balanceOf(address(perp)), custodyBefore - amount);
        if (protocol) fundBefore.protocolFees = 0;
        else fundBefore.creatorFees = 0;
        assertEq(abi.encode(perp.feeFund()), abi.encode(fundBefore));
        assertEq(abi.encode(perp.solvencyState()), abi.encode(solvencyBefore));
    }
}
