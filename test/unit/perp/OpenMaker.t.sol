// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "../../../src/Perp.sol";
import {console2} from "forge-std/console2.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "../../../src/libraries/Constants.sol";
import "../../../src/libraries/SharedStructs.sol";
import "../../../src/libraries/Errors.sol";

contract OpenMakerTest is Base {
    using SafeTransferLib for address;

    Perp public perp;

    function setUp() public override {
        super.setUp();
        perp = Perp(
            PERP_FACTORY.createPerp(PERP_OWNER, PERP_NAME, PERP_SYMBOL, PERP_TOKEN_URI, modules, EMA_WINDOW, PERP_SALT)
        );

        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.prank(MAKER_1_OPENER);
        USDC.safeApprove(address(perp), MAKER_1_MARGIN);
    }

    function test_openMaker() public {
        (, uint24 liqMrBefore, uint24 backstopMrBefore) = MARGIN_RATIOS.makerMarginRatios();
        Cumulatives memory cumlsBefore = cumulatives(perp);

        uint256 gasBefore = gasleft();

        vm.prank(MAKER_1_OPENER);
        uint256 posId = perp.openMaker(maker1Params);

        uint256 gasAfter = gasleft();
        console2.log("openMaker gas used", gasBefore - gasAfter);

        // position details
        Position memory pos = position(perp, posId);
        assertEq(perp.ownerOf(posId), MAKER_1_HOLDER);
        assertEq(pos.margin, MAKER_1_MARGIN);
        assertLt(pos.delta.amount0(), 0);
        assertLt(pos.delta.amount1(), 0);
        assertGe(pos.lastCumlFundingX96, cumlsBefore.fundingX96);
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
        (,,, uint40 lastTouch) = perp.rates();
        assertEq(lastTouch, block.timestamp);

        // perp state
        (uint128 longCap, uint128 shortCap) = perp.capacity();
        assertEq(longCap, details.capacity.long);
        assertEq(shortCap, details.capacity.short);
        (, uint128 totalMargin) = perp.solvencyState();
        assertEq(totalMargin, MAKER_1_MARGIN);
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
