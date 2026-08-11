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

contract BackstopMakerTest is Base {
    using SafeTransferLib for address;
    using SafeCastLib for *;

    Perp public perp;
    uint256 public makerPos1Id;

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

        // Funding capped at 1e18/day (Mechanism Z): the maker is driven below the backstop margin ratio
        // at the in-spec rate, which takes proportionally longer than at the old out-of-spec rate.
        skip(40 weeks);
        perp.touch();

        vm.startPrank(LIQUIDATOR);
        USDC.safeApprove(address(perp), BACKSTOP_MARGIN);
        perp.backstopMaker(makerPos1Id, BACKSTOP_MARGIN, BACKSTOP_RECIPIENT);
        vm.stopPrank();

        assertEq(USDC.balanceOf(LIQUIDATOR), liquidatorBalanceBefore - BACKSTOP_MARGIN);
        assertEq(perp.ownerOf(makerPos1Id), BACKSTOP_RECIPIENT);
    }

    function test_backstopMaker_Reverts_NonMakerPosition() public {
        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        uint256 taker1PosId = perp.openTaker(taker1Params);
        vm.stopPrank();

        vm.expectRevert(NonMakerPosition.selector);
        vm.prank(LIQUIDATOR);
        perp.backstopMaker(taker1PosId, BACKSTOP_MARGIN, BACKSTOP_RECIPIENT);
    }

    function test_backstopMaker_Reverts_NotLiquidatable() public {
        vm.expectRevert(NotLiquidatable.selector);
        vm.prank(LIQUIDATOR);
        perp.backstopMaker(makerPos1Id, BACKSTOP_MARGIN, BACKSTOP_RECIPIENT);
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

        // Funding capped at 1e18/day (Mechanism Z): accrue until the maker is backstoppable; the 1 USDC
        // top-up is still insufficient to restore it above the liquidation ratio (MarginRatioTooLow).
        skip(25 weeks);
        perp.touch();

        vm.startPrank(LIQUIDATOR);
        USDC.safeApprove(address(perp), insufficentMargin);
        vm.expectRevert(MarginRatioTooLow.selector);
        perp.backstopMaker(makerPos1Id, insufficentMargin, BACKSTOP_RECIPIENT);
        vm.stopPrank();
    }
}
