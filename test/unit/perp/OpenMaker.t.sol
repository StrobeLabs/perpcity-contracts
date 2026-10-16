// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../Base.sol";
import {console2} from "forge-std/console2.sol";
import "src/libraries/Constants.sol";
import "src/libraries/Structs.sol";
import {Errors} from "src/libraries/Errors.sol";

contract OpenMakerTest is Base {
    function setUp() public override {
        super.setUp();
        deal(USDC, users.maker1, MAKER_1_MARGIN);
    }

    function test_openMaker_Reverts_DeadlineExpired() public {
        OpenMakerParams memory params = maker1Params();
        params.deadline = 0;
        vm.expectRevert(Errors.DeadlineExpired.selector);
        vm.prank(users.maker1);
        perp.openMaker(params);
        assertEq(perp.nextPosId(), 1);
    }

    function test_openMaker_Reverts_MarginTooHigh() public {
        OpenMakerParams memory params = maker1Params();
        params.margin = uint128(type(int128).max) + 1;

        vm.expectRevert(Errors.MarginTooHigh.selector);
        vm.prank(users.maker1);
        perp.openMaker(params);
    }

    function test_openMaker_Reverts_MarginTooLow() public {
        OpenMakerParams memory params = maker1Params();
        params.margin = MIN_OPENING_MARGIN - 1;

        vm.expectRevert(Errors.MarginTooLow.selector);
        vm.prank(users.maker1);
        perp.openMaker(params);
    }

    function test_openMaker_Reverts_TicksOutOfBounds() public {
        OpenMakerParams memory params = maker1Params();
        params.tickLower = MIN_TICK - TICK_SPACING;

        vm.expectRevert(Errors.TicksOutOfBounds.selector);
        vm.prank(users.maker1);
        perp.openMaker(params);

        params.tickLower = MAKER_1_TICK_LOWER;
        params.tickUpper = MAX_TICK + TICK_SPACING;

        vm.expectRevert(Errors.TicksOutOfBounds.selector);
        vm.prank(users.maker1);
        perp.openMaker(params);
    }

    function test_openMaker_Reverts_ZeroLiquidity() public {
        OpenMakerParams memory params = maker1Params();
        params.liquidity = 0;

        vm.expectRevert(Errors.ZeroLiquidity.selector);
        vm.prank(users.maker1);
        perp.openMaker(params);
    }

    function test_openMaker_Reverts_ZeroCapacity() public {
        // narrow range straddling the current tick (39122) with dust liquidity: both capacity sides floor to zero
        OpenMakerParams memory params = maker1Params();
        params.tickLower = 39090;
        params.tickUpper = 39150;
        params.liquidity = 1000;

        vm.expectRevert(Errors.ZeroCapacity.selector);
        vm.prank(users.maker1);
        perp.openMaker(params);
    }

    function test_openMaker_Reverts_MaxAmtExceeded() public {
        OpenMakerParams memory params = maker1Params();
        params.maxAmt0In = 0;
        params.maxAmt1In = 0;

        vm.expectRevert(Errors.MaxAmtExceeded.selector);
        vm.prank(users.maker1);
        perp.openMaker(params);
    }

    function test_openMaker_Reverts_MarginRatioTooLow() public {
        OpenMakerParams memory params = maker1Params();
        params.liquidity += 100000000;

        vm.expectRevert(Errors.MarginRatioTooLow.selector);
        vm.prank(users.maker1);
        perp.openMaker(params);
    }

    function test_openMaker() public {
        Cumulatives memory cumlsBefore = cumulatives(perp);
        OpenMakerParams memory params = maker1Params();

        uint256 gasBefore = gasleft();

        vm.prank(users.maker1);
        uint256 posId = perp.openMaker(params);

        uint256 gasAfter = gasleft();
        console2.log("openMaker gas used", gasBefore - gasAfter);

        // position details
        Position memory pos = position(perp, posId);
        assertEq(perp.positionOwner(posId), users.maker1);
        assertEq(pos.margin, MAKER_1_MARGIN);
        assertLt(pos.delta.amount0(), 0);
        assertLt(pos.delta.amount1(), 0);
        assertGe(pos.lastCumlFundingX96, cumlsBefore.fundingX96);

        // maker details
        Maker memory details = makerDetails(perp, posId);
        assertEq(details.tickLower, MAKER_1_TICK_LOWER);
        assertEq(details.tickUpper, MAKER_1_TICK_UPPER);
        assertEq(details.liquidity, MAKER_1_LIQUIDITY);
        assertGt(makerCapacity(perp, details).long, 0);
        assertGt(makerCapacity(perp, details).short, 0);

        // perp last touch timestamp
        assertEq(perp.rates().lastTouch, block.timestamp);

        // perp state
        Capacity memory cap = perp.capacity();
        assertEq(cap.long, makerCapacity(perp, details).long);
        assertEq(cap.short, makerCapacity(perp, details).short);
        assertEq(perp.solvencyState().totalMargin, MAKER_1_MARGIN);
    }

    function test_openMaker_MaxMarginAccepted() public {
        uint128 maxMargin = uint128(type(int128).max);
        OpenMakerParams memory params = maker1Params();
        params.margin = maxMargin;
        deal(USDC, users.maker1, maxMargin);

        vm.prank(users.maker1);
        uint256 posId = perp.openMaker(params);

        assertEq(perp.positions(posId).margin, maxMargin);
    }

    function test_openMaker_DeadlineEqualsBlockTimestamp() public {
        OpenMakerParams memory params = maker1Params();
        params.deadline = uint64(block.timestamp);
        vm.prank(users.maker1);
        uint256 posId = perp.openMaker(params);
        assertEq(perp.positionOwner(posId), users.maker1);
        assertEq(perp.nextPosId(), 2);
    }

    function test_openMaker_MinimalCapacity() public {
        // same narrow range with just enough liquidity for both capacity sides to round to 1
        OpenMakerParams memory params = maker1Params();
        params.tickLower = 39090;
        params.tickUpper = 39150;
        params.liquidity = 6000;

        vm.prank(users.maker1);
        uint256 posId = perp.openMaker(params);

        Maker memory details = makerDetails(perp, posId);
        assertGt(makerCapacity(perp, details).long, 0);
        assertGt(makerCapacity(perp, details).short, 0);
    }

    function test_openMaker_SingleSidedCapacity() public {
        // Below-price liquidity supports long closes only.
        OpenMakerParams memory params = maker1Params();
        params.tickLower = MAKER_2_TICK_LOWER;
        params.tickUpper = MAKER_1_TICK_LOWER;
        params.liquidity = 100000000;

        vm.prank(users.maker1);
        uint256 posId = perp.openMaker(params);

        Maker memory details = makerDetails(perp, posId);
        assertGt(makerCapacity(perp, details).long, 0);
        assertEq(makerCapacity(perp, details).short, 0);
    }
}
