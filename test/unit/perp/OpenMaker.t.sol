// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "../../../src/Perp.sol";
import {console2} from "forge-std/console2.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "../../../src/libraries/Constants.sol";
import "../../../src/libraries/Structs.sol";
import "../../../src/libraries/Errors.sol";

contract OpenMakerTest is Base {
    using SafeTransferLib for address;

    Perp public perp;

    function setUp() public override {
        super.setUp();
        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
            )
        );

        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.prank(MAKER_1_OPENER);
        USDC.safeApprove(address(perp), MAKER_1_MARGIN);
    }

    function test_openMaker() public {
        (uint24 initMrBefore, uint24 liqMrBefore, uint24 backstopMrBefore) = MARGIN_RATIOS.makerMarginRatios();
        Cumulatives memory cumlsBefore = cumulatives(perp);

        uint256 gasBefore = gasleft();

        vm.prank(MAKER_1_OPENER);
        uint256 posId = perp.openMaker(maker1Params);

        uint256 gasAfter = gasleft();
        console2.log("openMaker gas used", gasBefore - gasAfter);

        // position details
        Position memory pos = position(perp, posId);
        assertEq(perp.positionOwner(posId), MAKER_1_HOLDER);
        assertEq(pos.margin, MAKER_1_MARGIN);
        assertLt(pos.delta.amount0(), 0);
        assertLt(pos.delta.amount1(), 0);
        assertGe(pos.lastCumlFundingX96, cumlsBefore.fundingX96);
        assertEq(pos.initMarginRatio, initMrBefore);
        assertEq(pos.liqMarginRatio, liqMrBefore);
        assertEq(pos.backstopMarginRatio, backstopMrBefore);

        // maker details
        Maker memory details = makerDetails(perp, posId);
        assertEq(details.tickLower, MAKER_1_TICK_LOWER);
        assertEq(details.tickUpper, MAKER_1_TICK_UPPER);
        assertEq(details.liquidity, MAKER_1_LIQUIDITY);
        assertGe(details.lastLongUtilEarningsX96, cumlsBefore.longUtilEarningsX96);
        assertGe(details.lastShortUtilEarningsX96, cumlsBefore.shortUtilEarningsX96);
        assertGt(details.capacity.long, 0);
        assertGt(details.capacity.short, 0);

        // perp last touch timestamp
        assertEq(perp.rates().lastTouch, block.timestamp);

        // perp state
        Capacity memory cap = perp.capacity();
        assertEq(cap.long, details.capacity.long);
        assertEq(cap.short, details.capacity.short);
        assertEq(perp.solvencyState().totalMargin, MAKER_1_MARGIN);
    }

    function test_openMaker_MaxMarginAccepted() public {
        uint128 maxMargin = uint128(type(int128).max);
        maker1Params.margin = maxMargin;
        deal(USDC, MAKER_1_OPENER, maxMargin);

        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(perp), maxMargin);
        uint256 posId = perp.openMaker(maker1Params);
        vm.stopPrank();

        assertEq(perp.positions(posId).margin, maxMargin);
    }

    function test_openMaker_Reverts_DeadlineExpired() public {
        maker1Params.deadline = 0;
        vm.expectRevert(DeadlineExpired.selector);
        vm.prank(MAKER_1_OPENER);
        perp.openMaker(maker1Params);
        assertEq(perp.nextPosId(), 1);
    }

    function test_openMaker_DeadlineEqualsBlockTimestamp() public {
        maker1Params.deadline = uint64(block.timestamp);
        vm.prank(MAKER_1_OPENER);
        uint256 posId = perp.openMaker(maker1Params);
        assertEq(perp.positionOwner(posId), MAKER_1_HOLDER);
        assertEq(perp.nextPosId(), 2);
    }

    function test_openMaker_Reverts_MarginTooHigh() public {
        maker1Params.margin = uint128(type(int128).max) + 1;

        vm.expectRevert(MarginTooHigh.selector);
        vm.prank(MAKER_1_OPENER);
        perp.openMaker(maker1Params);
    }

    function test_openMaker_Reverts_MarginTooLow() public {
        maker1Params.margin = MIN_OPENING_MARGIN - 1;

        vm.expectRevert(MarginTooLow.selector);
        vm.prank(MAKER_1_OPENER);
        perp.openMaker(maker1Params);
    }

    function test_openMaker_Reverts_TicksOutOfBounds() public {
        maker1Params.tickLower = MIN_TICK - TICK_SPACING;

        vm.expectRevert(TicksOutOfBounds.selector);
        vm.prank(MAKER_1_OPENER);
        perp.openMaker(maker1Params);

        maker1Params.tickLower = MAKER_1_TICK_LOWER;
        maker1Params.tickUpper = MAX_TICK + TICK_SPACING;

        vm.expectRevert(TicksOutOfBounds.selector);
        vm.prank(MAKER_1_OPENER);
        perp.openMaker(maker1Params);
    }

    function test_openMaker_Reverts_ZeroLiquidity() public {
        maker1Params.liquidity = 0;

        vm.expectRevert(ZeroLiquidity.selector);
        vm.prank(MAKER_1_OPENER);
        perp.openMaker(maker1Params);
    }

    function test_openMaker_Reverts_ZeroCapacity() public {
        // narrow range straddling the current tick (39122) with dust liquidity: both capacity sides floor to zero
        maker1Params.tickLower = 39090;
        maker1Params.tickUpper = 39150;
        maker1Params.liquidity = 1000;

        vm.expectRevert(ZeroCapacity.selector);
        vm.prank(MAKER_1_OPENER);
        perp.openMaker(maker1Params);
    }

    function test_openMaker_MinimalCapacity() public {
        // same narrow range with just enough liquidity for both capacity sides to round to 1
        maker1Params.tickLower = 39090;
        maker1Params.tickUpper = 39150;
        maker1Params.liquidity = 6000;

        vm.prank(MAKER_1_OPENER);
        uint256 posId = perp.openMaker(maker1Params);

        Maker memory details = makerDetails(perp, posId);
        assertGt(details.capacity.long, 0);
        assertGt(details.capacity.short, 0);
    }

    function test_openMaker_SingleSidedCapacity() public {
        // range fully below the current tick: long capacity is legitimately zero, short capacity is not
        maker1Params.tickLower = MAKER_2_TICK_LOWER;
        maker1Params.tickUpper = MAKER_1_TICK_LOWER;
        maker1Params.liquidity = 100000000;

        vm.prank(MAKER_1_OPENER);
        uint256 posId = perp.openMaker(maker1Params);

        Maker memory details = makerDetails(perp, posId);
        assertEq(details.capacity.long, 0);
        assertGt(details.capacity.short, 0);
    }

    function test_openMaker_Reverts_MaxAmtExceeded() public {
        maker1Params.maxAmt0In = 0;
        maker1Params.maxAmt1In = 0;

        vm.expectRevert(MaxAmtExceeded.selector);
        vm.prank(MAKER_1_OPENER);
        perp.openMaker(maker1Params);
    }

    function test_openMaker_Reverts_MarginRatioTooLow() public {
        maker1Params.liquidity += 100000000;

        vm.expectRevert(MarginRatioTooLow.selector);
        vm.prank(MAKER_1_OPENER);
        perp.openMaker(maker1Params);
    }
}
