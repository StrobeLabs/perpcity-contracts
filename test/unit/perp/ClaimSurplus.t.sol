// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../Base.sol";
import {Perp} from "src/Perp.sol";
import {IPerp} from "src/interfaces/IPerp.sol";
import {WithdrawalController} from "src/WithdrawalController.sol";
import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import "src/libraries/Constants.sol";
import "src/libraries/Structs.sol";
import {Errors} from "src/libraries/Errors.sol";

abstract contract ClaimSurplusBaseTest is Base {
    using SafeTransferLib for address;

    WithdrawalController public controller;

    function setUp() public override {
        super.setUp();
        perp = createPerp(modules, WithdrawalConfig({capacity: 50e6, refillPerSecond: 0, challengeWindow: 1 days}));
        controller = WithdrawalController(perp.withdrawalController());
        openMaker1();
        openTaker1();
    }

    function gift(uint256 amount) internal {
        deal(USDC, address(perp), USDC.balanceOf(address(perp)) + amount);
    }

    function books() internal view returns (bytes32) {
        return keccak256(
            abi.encode(
                perp.solvencyState(),
                perp.feeFund(),
                perp.positions(posIds.maker1),
                perp.positions(posIds.taker1),
                perp.cumulatives(),
                perp.rates()
            )
        );
    }

    function controllerState() internal view returns (bytes32) {
        (uint128 capacity, uint128 available, uint128 refill, uint48 updated) = controller.rateLimit();
        return keccak256(
            abi.encode(
                capacity,
                available,
                refill,
                updated,
                controller.totalReserved(),
                controller.nextClaimId(),
                USDC.balanceOf(address(controller))
            )
        );
    }

    function assertClaim(uint256 amount) internal {
        uint256 accountedBefore = perp.accountedTvl();
        uint256 recipientBefore = USDC.balanceOf(users.feeRecipient);
        bytes32 booksBefore = books();
        bytes32 controllerBefore = controllerState();
        gift(amount);
        vm.expectEmit(true, false, false, true, address(perp));
        emit IPerp.SurplusRecovered(users.feeRecipient, amount);
        vm.prank(address(marketGovernor));
        assertEq(perp.claimSurplus(users.feeRecipient), amount);
        assertEq(USDC.balanceOf(users.feeRecipient), recipientBefore + amount);
        assertEq(USDC.balanceOf(address(perp)), accountedBefore);
        assertEq(perp.accountedTvl(), accountedBefore);
        assertEq(books(), booksBefore);
        assertEq(controllerState(), controllerBefore);
    }
}

contract ClaimSurplusFuzzTest is ClaimSurplusBaseTest {
    function testFuzz_claimSurplus(uint256 raw) public {
        assertClaim(bound(raw, 1, 1_000_000e6));
    }
}

contract ClaimSurplusTest is ClaimSurplusBaseTest {
    using SafeTransferLib for address;

    function test_claimSurplus_transfersOnlySurplus() public {
        assertGt(perp.solvencyState().totalMargin, 0);
        FeeFund memory feeFund = perp.feeFund();
        assertGt(feeFund.insurance, 0);
        assertGt(feeFund.creatorFees, 0);
        assertGt(feeFund.protocolFees, 0);
        assertClaim(1_000e6);
    }

    function test_claimSurplus_OneAtom() public {
        assertClaim(1);
    }

    function test_claimSurplus_AboveUint128Max() public {
        assertClaim(uint256(type(uint128).max) + 1);
    }

    function test_claimSurplus_Reverts_NoSurplus() public {
        assertEq(USDC.balanceOf(address(perp)), perp.accountedTvl());
        vm.expectRevert(Errors.NoSurplus.selector);
        vm.prank(address(marketGovernor));
        perp.claimSurplus(users.feeRecipient);
    }

    function test_claimSurplus_Reverts_BalanceBelowAccounted() public {
        uint256 balance = perp.accountedTvl() - 1;
        deal(USDC, address(perp), balance);
        vm.expectRevert(Errors.NoSurplus.selector);
        vm.prank(address(marketGovernor));
        perp.claimSurplus(users.feeRecipient);
        assertEq(USDC.balanceOf(address(perp)), balance);
    }

    function test_claimSurplus_Reverts_AlreadyClaimed() public {
        assertClaim(1e6);
        vm.recordLogs();
        vm.expectRevert(Errors.NoSurplus.selector);
        vm.prank(address(marketGovernor));
        perp.claimSurplus(users.feeRecipient);
        assertEq(vm.getRecordedLogs().length, 0);
    }

    function test_claimSurplus_Reverts_OwnerAndStranger() public {
        gift(1e6);
        vm.expectRevert(Errors.NotGovernor.selector);
        perp.claimSurplus(users.feeRecipient);
        vm.expectRevert(Errors.NotGovernor.selector);
        vm.prank(users.perpOwner);
        perp.claimSurplus(users.feeRecipient);
    }

    function test_claimSurplus_Reverts_Abdicated() public {
        gift(1e6);
        vm.prank(address(marketGovernor));
        perp.abdicate(Perp.claimSurplus.selector);
        vm.expectRevert(Errors.Abdicated.selector);
        vm.prank(address(marketGovernor));
        perp.claimSurplus(users.feeRecipient);
    }

    function test_claimSurplus_Reverts_ZeroRecipient() public {
        gift(1e6);
        vm.expectRevert(Errors.ZeroAddress.selector);
        vm.prank(address(marketGovernor));
        perp.claimSurplus(address(0));
    }

    function test_claimSurplus_BypassesPausedController() public {
        vm.prank(users.perpOwner);
        controller.pauseReleases();
        assertClaim(1e6);
        assertTrue(controller.releasesPaused());
    }

    function test_claimSurplus_BypassesEmptyBucketAndPreservesClaim() public {
        vm.prank(users.perpOwner);
        controller.lowerRateLimit(0, 0);
        vm.prank(users.taker1);
        perp.adjustTaker(takerMarginParams(posIds.taker1, -1e6));
        assertEq(controller.totalReserved(), 1e6);
        (uint128 original, uint128 current, address recipient, uint48 created, ClaimStatus status, bool paused) =
            controller.claims(1);
        bytes32 claimBefore = keccak256(abi.encode(original, current, recipient, created, status, paused));
        assertClaim(1_000e6);
        (original, current, recipient, created, status, paused) = controller.claims(1);
        assertEq(keccak256(abi.encode(original, current, recipient, created, status, paused)), claimBefore);
        skip(controller.challengeWindow());
        controller.release(1);
        assertEq(USDC.balanceOf(users.taker1), 1e6);
    }

    function test_claimSurplus_ControllerDisabled() public {
        vm.prank(address(marketGovernor));
        perp.setWithdrawalController(address(0));
        assertClaim(1e6);
    }

    function test_claimSurplus_RevertingControllerDoesNotBlockTransfer() public {
        vm.mockCallRevert(
            address(controller), abi.encodeWithSelector(controller.requestPayout.selector), abi.encode("unavailable")
        );
        assertClaim(1e6);
    }

    function test_claimSurplus_WhileBadDebt() public {
        moveIndexAndSettle(perp, INITIAL_INDEX / 2, 1 days);
        uint128 exposure = fullTakerAmount(posIds.taker1);
        vm.prank(users.liquidator);
        perp.liquidateTaker(posIds.taker1, users.liquidationFeeRecipient, exposure);
        assertGt(perp.solvencyState().badDebt, 0);
        assertClaim(1_000e6);
    }

    function test_claimSurplus_Reverts_TransferFailedAndPreservesState() public {
        gift(1e6);
        bytes32 booksBefore = books();
        bytes32 controllerBefore = controllerState();
        uint256 balanceBefore = USDC.balanceOf(address(perp));
        vm.mockCall(
            USDC, abi.encodeWithSignature("transfer(address,uint256)", users.feeRecipient, 1e6), abi.encode(false)
        );
        vm.expectRevert(SafeTransferLib.TransferFailed.selector);
        vm.prank(address(marketGovernor));
        perp.claimSurplus(users.feeRecipient);
        assertEq(USDC.balanceOf(address(perp)), balanceBefore);
        assertEq(USDC.balanceOf(users.feeRecipient), 0);
        assertEq(books(), booksBefore);
        assertEq(controllerState(), controllerBefore);
    }

    function test_claimSurplus_WhileBeaconStale() public {
        gift(1e6);
        skip(LATENCY + 1);
        vm.mockCallRevert(address(modules.beacon), abi.encodeWithSignature("index()"), abi.encode("stale"));
        uint256 accountedBefore = perp.accountedTvl();
        vm.prank(address(marketGovernor));
        assertEq(perp.claimSurplus(users.feeRecipient), 1e6);
        assertEq(USDC.balanceOf(users.feeRecipient), 1e6);
        assertEq(USDC.balanceOf(address(perp)), accountedBefore);
    }
}
