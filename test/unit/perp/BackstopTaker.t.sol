// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "../../../src/Perp.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "../../../src/libraries/Constants.sol";
import "../../../src/libraries/Errors.sol";
import "../../../src/libraries/Structs.sol";
import {console2} from "forge-std/console2.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";

contract BackstopTakerTest is Base {
    using SafeTransferLib for address;
    using SafeCastLib for *;

    Perp public perp;
    uint256 public makerPos1Id;
    uint256 public takerPos1Id;

    function setUp() public override {
        super.setUp();
        perp = Perp(
            PERP_FACTORY.createPerp(PERP_OWNER, PERP_NAME, PERP_SYMBOL, PERP_TOKEN_URI, modules, EMA_WINDOW, PERP_SALT)
        );

        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(perp), MAKER_1_MARGIN);
        makerPos1Id = perp.openMaker(maker1Params);
        vm.stopPrank();

        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        takerPos1Id = perp.openTaker(taker1Params);
        vm.stopPrank();
    }

    function test_backstopTaker() public {
        deal(USDC, LIQUIDATOR, BACKSTOP_MARGIN);
        uint256 liquidatorBalanceBefore = USDC.balanceOf(LIQUIDATOR);

        updateBeacon(INITIAL_INDEX * 1 / 2);
        perp.touch();

        skip(1 hours);
        perp.touch();

        // Funding capped at 1e18/day (Mechanism Z): the same premium accrues at the in-spec cap, so
        // driving the taker below the backstop margin ratio takes proportionally longer.
        skip(20 days);
        perp.touch();

        vm.startPrank(LIQUIDATOR);
        USDC.safeApprove(address(perp), BACKSTOP_MARGIN);
        perp.backstopTaker(takerPos1Id, BACKSTOP_MARGIN, BACKSTOP_RECIPIENT);
        vm.stopPrank();

        assertEq(USDC.balanceOf(LIQUIDATOR), liquidatorBalanceBefore - BACKSTOP_MARGIN);
        assertEq(perp.ownerOf(takerPos1Id), BACKSTOP_RECIPIENT);
    }

    function test_backstopTaker_Reverts_NonTakerPosition() public {
        vm.expectRevert(NonTakerPosition.selector);
        vm.prank(LIQUIDATOR);
        perp.backstopTaker(makerPos1Id, BACKSTOP_MARGIN, BACKSTOP_RECIPIENT);
    }

    function test_backstopTaker_Reverts_PositionDoesNotExist() public {
        vm.expectRevert(PositionDoesNotExist.selector);
        vm.prank(LIQUIDATOR);
        perp.backstopTaker(takerPos1Id + 1, BACKSTOP_MARGIN, BACKSTOP_RECIPIENT);
    }

    function test_backstopTaker_Reverts_NotLiquidatable() public {
        vm.expectRevert(NotLiquidatable.selector);
        vm.prank(LIQUIDATOR);
        perp.backstopTaker(takerPos1Id, BACKSTOP_MARGIN, BACKSTOP_RECIPIENT);
    }

    function test_backstopTaker_Reverts_MarginRatioTooLow() public {
        uint128 insufficentMargin = 1e6;
        deal(USDC, LIQUIDATOR, insufficentMargin);

        updateBeacon(INITIAL_INDEX * 1 / 2);
        perp.touch();

        skip(1 hours);
        perp.touch();

        // Funding capped at 1e18/day (Mechanism Z): accrue just past the backstop margin ratio so the
        // position is backstoppable, but the insufficient 1 USDC top-up cannot restore it above the
        // liquidation ratio (MarginRatioTooLow). A deeper accrual would drive the residual negative.
        skip(17 days);
        perp.touch();

        vm.startPrank(LIQUIDATOR);
        USDC.safeApprove(address(perp), insufficentMargin);
        vm.expectRevert(MarginRatioTooLow.selector);
        perp.backstopTaker(takerPos1Id, insufficentMargin, BACKSTOP_RECIPIENT);
        vm.stopPrank();
    }
}
