// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {PublishedPositionState} from "../../utils/PublishedPositionState.sol";
import {IPerp} from "src/interfaces/IPerp.sol";
import {Base} from "../../Base.sol";
import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import {Vm} from "forge-std/Vm.sol";

contract BackstopMakerTest is Base {
    using SafeTransferLib for address;

    function setUp() public override {
        super.setUp();
        openMaker1();
    }

    function test_backstopMaker_Reverts_DeadlineExpired() public {
        expectRevert_DeadlineExpired(
            users.backstopper,
            abi.encodeCall(perp.backstopMaker, (posIds.maker1, BACKSTOP_MARGIN, users.positionRecipient, 0))
        );
        assertEq(perp.positionOwner(posIds.maker1), users.maker1);
    }

    function test_backstopMaker_Reverts_NonMakerPosition() public {
        openTaker1();

        vm.expectRevert(Errors.NonMakerPosition.selector);
        vm.prank(users.backstopper);
        perp.backstopMaker(posIds.taker1, BACKSTOP_MARGIN, users.positionRecipient, EXPIRE_AFTER);
    }

    function test_backstopMaker_Reverts_ZeroAddress() public {
        vm.expectRevert(Errors.ZeroAddress.selector);
        vm.prank(users.backstopper);
        perp.backstopMaker(posIds.maker1, BACKSTOP_MARGIN, address(0), EXPIRE_AFTER);
    }

    function test_backstopMaker_Reverts_MarginTooHigh() public {
        vm.expectRevert(Errors.MarginTooHigh.selector);
        perp.backstopMaker(posIds.maker1, uint128(type(int128).max) + 1, users.positionRecipient, EXPIRE_AFTER);
    }

    function test_backstopMaker_Reverts_NotLiquidatable() public {
        vm.expectRevert(Errors.NotLiquidatable.selector);
        vm.prank(users.backstopper);
        perp.backstopMaker(posIds.maker1, BACKSTOP_MARGIN, users.positionRecipient, EXPIRE_AFTER);
    }

    function test_backstopMaker_Reverts_MarginRatioTooLow() public {
        uint128 insufficentMargin = 1e6;
        deal(USDC, users.backstopper, insufficentMargin);

        openTaker1();

        moveIndexAndSettle(perp, INITIAL_INDEX * 3 / 2, 1 weeks);

        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        vm.prank(users.backstopper);
        perp.backstopMaker(posIds.maker1, insufficentMargin, users.positionRecipient, EXPIRE_AFTER);
    }

    function test_backstopMaker() public {
        deal(USDC, users.backstopper, BACKSTOP_MARGIN);
        uint256 backstopperBalanceBefore = USDC.balanceOf(users.backstopper);

        openTaker1();

        moveIndexAndSettle(perp, INITIAL_INDEX * 3 / 2, 1 weeks);

        PublishedPositionState.State memory publishedBefore = PublishedPositionState.snapshot(perp, posIds.maker1);
        vm.recordLogs();
        vm.expectEmit(address(perp));
        emit IPerp.PositionOwnerUpdated(posIds.maker1, users.maker1, users.positionRecipient);
        vm.prank(users.backstopper);
        perp.backstopMaker(posIds.maker1, BACKSTOP_MARGIN, users.positionRecipient, EXPIRE_AFTER);
        PublishedPositionState.check(perp, posIds.maker1, publishedBefore, vm.getRecordedLogs());

        assertEq(USDC.balanceOf(users.backstopper), backstopperBalanceBefore - BACKSTOP_MARGIN);
        assertEq(perp.positionOwner(posIds.maker1), users.positionRecipient);
    }

    function test_backstopMaker_SelfRecipientPreservesOwnership() public {
        openTaker1();

        moveIndexAndSettle(perp, INITIAL_INDEX * 3 / 2, 1 weeks);

        deal(USDC, users.backstopper, BACKSTOP_MARGIN);
        vm.recordLogs();
        vm.prank(users.backstopper);
        perp.backstopMaker(posIds.maker1, BACKSTOP_MARGIN, users.maker1, EXPIRE_AFTER);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(perp.positionOwner(posIds.maker1), users.maker1, "owner changed on self-recipient backstop");
        assertFalse(hasOwnerUpdate(logs), "self-recipient backstop emitted an ownership update");

        // the unchanged owner can still adjust the position
        int128 marginDelta = 1e6;
        deal(USDC, users.maker1, uint128(marginDelta));
        vm.prank(users.maker1);
        perp.adjustMaker(makerMarginParams(posIds.maker1, marginDelta));
    }

    function test_backstopMaker_DeadlineEqualsBlockTimestamp() public {
        openTaker1();

        moveIndexAndSettle(perp, INITIAL_INDEX * 3 / 2, 1 weeks);

        deal(USDC, users.backstopper, BACKSTOP_MARGIN);
        vm.prank(users.backstopper);
        perp.backstopMaker(posIds.maker1, BACKSTOP_MARGIN, users.positionRecipient, uint64(block.timestamp));

        assertEq(perp.positionOwner(posIds.maker1), users.positionRecipient);
    }
}
