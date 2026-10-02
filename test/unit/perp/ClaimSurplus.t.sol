// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "src/Perp.sol";
import {IPerp} from "src/interfaces/IPerp.sol";
import {WithdrawalController} from "src/WithdrawalController.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "src/libraries/Constants.sol";
import "src/libraries/Structs.sol";
import {Errors} from "src/libraries/Errors.sol";

abstract contract ClaimSurplusBaseTest is Base {
    using SafeTransferLib for address;

    Perp public perp;
    WithdrawalController public controller;
    uint256 internal makerPosId;
    uint256 internal takerPosId;

    function setUp() public override {
        super.setUp();
        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER,
                address(marketGovernor),
                modules,
                EMA_WINDOW,
                LATENCY,
                PERP_SALT,
                WithdrawalConfig({capacity: 50e6, refillPerSecond: 0, challengeWindow: 1 days})
            )
        );
        controller = WithdrawalController(perp.withdrawalController());
        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(perp), MAKER_1_MARGIN);
        makerPosId = perp.openMaker(maker1Params);
        vm.stopPrank();
        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        takerPosId = perp.openTaker(taker1Params);
        vm.stopPrank();
    }

    function gift(uint256 amount) internal {
        deal(USDC, address(perp), USDC.balanceOf(address(perp)) + amount);
    }

    function books() internal view returns (bytes32) {
        return keccak256(
            abi.encode(
                perp.solvencyState(),
                perp.feeFund(),
                perp.positions(makerPosId),
                perp.positions(takerPosId),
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
        uint256 recipientBefore = USDC.balanceOf(FEE_RECIPIENT);
        bytes32 booksBefore = books();
        bytes32 controllerBefore = controllerState();
        gift(amount);
        vm.expectEmit(true, false, false, true, address(perp));
        emit IPerp.SurplusRecovered(FEE_RECIPIENT, amount);
        vm.prank(address(marketGovernor));
        assertEq(perp.claimSurplus(FEE_RECIPIENT), amount);
        assertEq(USDC.balanceOf(FEE_RECIPIENT), recipientBefore + amount);
        assertEq(USDC.balanceOf(address(perp)), accountedBefore);
        assertEq(perp.accountedTvl(), accountedBefore);
        assertEq(books(), booksBefore);
        assertEq(controllerState(), controllerBefore);
    }
}

contract ClaimSurplusFuzzTest is ClaimSurplusBaseTest {
    /// forge-config: default.fuzz.runs = 256
    /// forge-config: ci.fuzz.runs = 1024
    function testFuzz_claimSurplus(uint256 raw) public {
        assertClaim(bound(raw, 1, 1_000_000e6));
    }
}

contract ClaimSurplusTest is ClaimSurplusBaseTest {
    using SafeTransferLib for address;

    function test_claimSurplus_transfersOnlySurplus() public {
        assertGt(perp.solvencyState().totalMargin, 0);
        FeeFund memory fees = perp.feeFund();
        assertGt(fees.insurance, 0);
        assertGt(fees.creatorFees, 0);
        assertGt(fees.protocolFees, 0);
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
        perp.claimSurplus(FEE_RECIPIENT);
    }

    function test_claimSurplus_Reverts_BalanceBelowAccounted() public {
        uint256 balance = perp.accountedTvl() - 1;
        deal(USDC, address(perp), balance);
        vm.expectRevert(Errors.NoSurplus.selector);
        vm.prank(address(marketGovernor));
        perp.claimSurplus(FEE_RECIPIENT);
        assertEq(USDC.balanceOf(address(perp)), balance);
    }

    function test_claimSurplus_Reverts_AlreadyClaimed() public {
        assertClaim(1e6);
        vm.recordLogs();
        vm.expectRevert(Errors.NoSurplus.selector);
        vm.prank(address(marketGovernor));
        perp.claimSurplus(FEE_RECIPIENT);
        assertEq(vm.getRecordedLogs().length, 0);
    }

    function test_claimSurplus_Reverts_OwnerAndStranger() public {
        gift(1e6);
        vm.expectRevert(Errors.NotGovernor.selector);
        perp.claimSurplus(FEE_RECIPIENT);
        vm.expectRevert(Errors.NotGovernor.selector);
        vm.prank(PERP_OWNER);
        perp.claimSurplus(FEE_RECIPIENT);
    }

    function test_claimSurplus_Reverts_Abdicated() public {
        gift(1e6);
        vm.prank(address(marketGovernor));
        perp.abdicate(Perp.claimSurplus.selector);
        vm.expectRevert(Errors.Abdicated.selector);
        vm.prank(address(marketGovernor));
        perp.claimSurplus(FEE_RECIPIENT);
    }

    function test_claimSurplus_Reverts_ZeroRecipient() public {
        gift(1e6);
        vm.expectRevert(Errors.ZeroAddress.selector);
        vm.prank(address(marketGovernor));
        perp.claimSurplus(address(0));
    }

    function test_claimSurplus_BypassesPausedController() public {
        vm.prank(PERP_OWNER);
        controller.pauseReleases();
        assertClaim(1e6);
        assertTrue(controller.releasesPaused());
    }

    function test_claimSurplus_BypassesEmptyBucketAndPreservesClaim() public {
        vm.prank(PERP_OWNER);
        controller.lowerRateLimit(0, 0);
        vm.prank(TAKER_1_HOLDER);
        perp.adjustTaker(
            AdjustTakerParams({
                posId: takerPosId,
                marginDelta: -1e6,
                perpDelta: 0,
                amt1Limit: 0,
                maxTotalFee: 0,
                reduceOnly: false,
                deadline: EXPIRE_AFTER
            })
        );
        assertEq(controller.totalReserved(), 1e6);
        (uint128 original, uint128 current, address recipient, uint48 created, ClaimStatus status, bool paused) =
            controller.claims(1);
        bytes32 claimBefore = keccak256(abi.encode(original, current, recipient, created, status, paused));
        assertClaim(1_000e6);
        (original, current, recipient, created, status, paused) = controller.claims(1);
        assertEq(keccak256(abi.encode(original, current, recipient, created, status, paused)), claimBefore);
        skip(controller.challengeWindow());
        controller.release(1);
        assertEq(USDC.balanceOf(TAKER_1_HOLDER), 1e6);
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
        updateBeacon(INITIAL_INDEX / 2);
        perp.touch();
        skip(1 hours);
        perp.touch();
        skip(1 days);
        perp.touch();
        uint128 exposure = uint128(uint256(int256(perp.positions(takerPosId).delta.amount0())));
        vm.prank(LIQUIDATOR);
        perp.liquidateTaker(takerPosId, LIQUIDATION_FEE_RECIPIENT, exposure);
        assertGt(perp.solvencyState().badDebt, 0);
        assertClaim(1_000e6);
    }

    function test_claimSurplus_Reverts_TransferFailedAndPreservesState() public {
        gift(1e6);
        bytes32 booksBefore = books();
        bytes32 controllerBefore = controllerState();
        uint256 balanceBefore = USDC.balanceOf(address(perp));
        vm.mockCall(USDC, abi.encodeWithSignature("transfer(address,uint256)", FEE_RECIPIENT, 1e6), abi.encode(false));
        vm.expectRevert(SafeTransferLib.TransferFailed.selector);
        vm.prank(address(marketGovernor));
        perp.claimSurplus(FEE_RECIPIENT);
        assertEq(USDC.balanceOf(address(perp)), balanceBefore);
        assertEq(USDC.balanceOf(FEE_RECIPIENT), 0);
        assertEq(books(), booksBefore);
        assertEq(controllerState(), controllerBefore);
    }

    function test_claimSurplus_WhileBeaconStale() public {
        gift(1e6);
        skip(LATENCY + 1);
        vm.mockCallRevert(address(modules.beacon), abi.encodeWithSignature("index()"), abi.encode("stale"));
        uint256 accountedBefore = perp.accountedTvl();
        vm.prank(address(marketGovernor));
        assertEq(perp.claimSurplus(FEE_RECIPIENT), 1e6);
        assertEq(USDC.balanceOf(FEE_RECIPIENT), 1e6);
        assertEq(USDC.balanceOf(address(perp)), accountedBefore);
    }
}
