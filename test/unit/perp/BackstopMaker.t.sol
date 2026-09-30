// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {PublishedPositionState} from "../../utils/PublishedPositionState.sol";
import {IPerp} from "src/interfaces/IPerp.sol";
import {Base} from "../../UnitBase.sol";
import {Perp} from "src/Perp.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import "src/libraries/Structs.sol";
import {Vm} from "forge-std/Vm.sol";

contract BackstopMakerTest is Base {
    using SafeTransferLib for address;
    Perp public perp;
    uint256 public makerPos1Id;

    function setUp() public override {
        super.setUp();
        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
            )
        );

        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(perp), MAKER_1_MARGIN);
        makerPos1Id = perp.openMaker(maker1Params);
        vm.stopPrank();
    }

    function test_backstopMaker() public {
        deal(USDC, LIQUIDATOR, BACKSTOP_MARGIN);
        uint256 liquidatorBalanceBefore = USDC.balanceOf(LIQUIDATOR);

        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        perp.openTaker(taker1Params);
        vm.stopPrank();

        updateBeacon(INITIAL_INDEX * 3 / 2);
        perp.touch();

        skip(1 hours);
        perp.touch();

        skip(1 weeks);
        perp.touch();

        PublishedPositionState.State memory publishedBefore = PublishedPositionState.snapshot(perp, makerPos1Id);
        vm.recordLogs();
        vm.startPrank(LIQUIDATOR);
        USDC.safeApprove(address(perp), BACKSTOP_MARGIN);
        vm.expectEmit(address(perp));
        emit IPerp.PositionOwnerUpdated(makerPos1Id, MAKER_1_HOLDER, BACKSTOP_RECIPIENT);
        perp.backstopMaker(makerPos1Id, BACKSTOP_MARGIN, BACKSTOP_RECIPIENT, EXPIRE_AFTER);
        vm.stopPrank();
        PublishedPositionState.check(perp, makerPos1Id, publishedBefore, vm.getRecordedLogs());

        assertEq(USDC.balanceOf(LIQUIDATOR), liquidatorBalanceBefore - BACKSTOP_MARGIN);
        assertEq(perp.positionOwner(makerPos1Id), BACKSTOP_RECIPIENT);
    }

    function test_backstopMaker_SelfRecipientPreservesOwnership() public {
        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        perp.openTaker(taker1Params);
        vm.stopPrank();

        updateBeacon(INITIAL_INDEX * 3 / 2);
        perp.touch();
        skip(1 hours);
        perp.touch();
        skip(1 weeks);
        perp.touch();

        deal(USDC, LIQUIDATOR, BACKSTOP_MARGIN);
        vm.recordLogs();
        vm.startPrank(LIQUIDATOR);
        USDC.safeApprove(address(perp), BACKSTOP_MARGIN);
        perp.backstopMaker(makerPos1Id, BACKSTOP_MARGIN, MAKER_1_HOLDER, EXPIRE_AFTER);
        vm.stopPrank();
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(perp.positionOwner(makerPos1Id), MAKER_1_HOLDER, "owner changed on self-recipient backstop");
        assertFalse(_hasOwnerUpdate(logs), "self-recipient backstop emitted an ownership update");

        // the unchanged owner can still adjust the position
        int128 marginDelta = 1e6;
        deal(USDC, MAKER_1_HOLDER, uint128(marginDelta));
        vm.startPrank(MAKER_1_HOLDER);
        USDC.safeApprove(address(perp), uint128(marginDelta));
        perp.adjustMaker(
            AdjustMakerParams({
                posId: makerPos1Id,
                marginDelta: marginDelta,
                liquidityDelta: 0,
                amt0Limit: 0,
                amt1Limit: 0,
                deadline: EXPIRE_AFTER
            })
        );
        vm.stopPrank();
    }

    function test_backstopMaker_Reverts_DeadlineExpired() public {
        vm.expectRevert(Errors.DeadlineExpired.selector);
        vm.prank(LIQUIDATOR);
        perp.backstopMaker(makerPos1Id, BACKSTOP_MARGIN, BACKSTOP_RECIPIENT, 0);
        assertEq(perp.positionOwner(makerPos1Id), MAKER_1_HOLDER);
    }

    function test_backstopMaker_DeadlineEqualsBlockTimestamp() public {
        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        perp.openTaker(taker1Params);
        vm.stopPrank();

        updateBeacon(INITIAL_INDEX * 3 / 2);
        perp.touch();
        skip(1 hours);
        perp.touch();
        skip(1 weeks);
        perp.touch();

        deal(USDC, LIQUIDATOR, BACKSTOP_MARGIN);
        vm.startPrank(LIQUIDATOR);
        USDC.safeApprove(address(perp), BACKSTOP_MARGIN);
        perp.backstopMaker(makerPos1Id, BACKSTOP_MARGIN, BACKSTOP_RECIPIENT, uint64(block.timestamp));
        vm.stopPrank();

        assertEq(perp.positionOwner(makerPos1Id), BACKSTOP_RECIPIENT);
    }

    function test_backstopMaker_Reverts_NonMakerPosition() public {
        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        uint256 taker1PosId = perp.openTaker(taker1Params);
        vm.stopPrank();

        vm.expectRevert(Errors.NonMakerPosition.selector);
        vm.prank(LIQUIDATOR);
        perp.backstopMaker(taker1PosId, BACKSTOP_MARGIN, BACKSTOP_RECIPIENT, EXPIRE_AFTER);
    }

    function test_backstopMaker_Reverts_ZeroAddress() public {
        vm.expectRevert(Errors.ZeroAddress.selector);
        vm.prank(LIQUIDATOR);
        perp.backstopMaker(makerPos1Id, BACKSTOP_MARGIN, address(0), EXPIRE_AFTER);
    }

    function test_backstopMaker_Reverts_MarginTooHigh() public {
        vm.expectRevert(Errors.MarginTooHigh.selector);
        perp.backstopMaker(makerPos1Id, uint128(type(int128).max) + 1, BACKSTOP_RECIPIENT, EXPIRE_AFTER);
    }

    function test_backstopMaker_Reverts_NotLiquidatable() public {
        vm.expectRevert(Errors.NotLiquidatable.selector);
        vm.prank(LIQUIDATOR);
        perp.backstopMaker(makerPos1Id, BACKSTOP_MARGIN, BACKSTOP_RECIPIENT, EXPIRE_AFTER);
    }

    function test_backstopMaker_Reverts_MarginRatioTooLow() public {
        uint128 insufficentMargin = 1e6;
        deal(USDC, LIQUIDATOR, insufficentMargin);

        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        perp.openTaker(taker1Params);
        vm.stopPrank();

        updateBeacon(INITIAL_INDEX * 3 / 2);
        perp.touch();

        skip(1 hours);
        perp.touch();

        skip(1 weeks);
        perp.touch();

        vm.startPrank(LIQUIDATOR);
        USDC.safeApprove(address(perp), insufficentMargin);
        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        perp.backstopMaker(makerPos1Id, insufficentMargin, BACKSTOP_RECIPIENT, EXPIRE_AFTER);
        vm.stopPrank();
    }

    function _hasOwnerUpdate(Vm.Log[] memory logs) internal view returns (bool) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(perp) && logs[i].topics[0] == IPerp.PositionOwnerUpdated.selector) {
                return true;
            }
        }
        return false;
    }
}
