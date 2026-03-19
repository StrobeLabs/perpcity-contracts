// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../Base.sol";
import {IPerp} from "../../src/interfaces/IPerp.sol";
import {Perp} from "../../src/Perp.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {USDC} from "../../src/libraries/Constants.sol";

contract AdjustMakerTest is Base {
    function test_adjustMaker_reverts_UnauthorizedCaller() public {
        (, Perp perp,) = deployBeaconAndPerp();
        uint256 posId = openMaker(perp);

        vm.expectRevert(IPerp.UnauthorizedCaller.selector);
        vm.prank(OPEN_TAKER_CALLER);
        perp.adjustMaker(posId, 0, 1, MAX_AMT0_IN, MAX_AMT1_IN);
    }

    function test_adjustMaker_success_full_remove_converts_into_taker_when_inventory_remains() public {
        (, Perp perp,) = deployBeaconAndPerp();
        uint256 posId = openMaker(perp);

        vm.prank(MAKER_HOLDER);
        perp.adjustMaker(posId, 0, -int128(LIQUIDITY), 0, 0);

        IPerp.Position memory pos = position(perp, posId);
        IPerp.TakerDetails memory details = takerDetails(perp, posId);
        assertEq(perp.ownerOf(posId), MAKER_HOLDER);
        assertTrue(pos.delta.amount0() != 0);
        assertEq(details.lastCumlBadDebtX96, 0);
        assertEq(details.lastCumlUtilFeesX96, 0);
    }

    function test_adjustMaker_success_adds_margin_and_liquidity() public {
        (, Perp perp,) = deployBeaconAndPerp();
        uint256 posId = openMaker(perp);

        deal(USDC, MAKER_HOLDER, 50e6);
        vm.startPrank(MAKER_HOLDER);
        SafeTransferLib.safeApprove(USDC, address(perp), 50e6);
        perp.adjustMaker(posId, 50e6, 0.2e8, MAX_AMT0_IN, MAX_AMT1_IN);
        vm.stopPrank();

        IPerp.Position memory pos = position(perp, posId);
        IPerp.MakerDetails memory details = makerDetails(perp, posId);
        assertGt(pos.margin, int256(uint256(MAKER_MARGIN)));
        assertEq(details.liquidity, 1.2e8);
    }

    function test_adjustMaker_success_collects_fees_with_zero_liquidity_delta() public {
        (, Perp perp,) = deployBeaconAndPerp();
        uint256 posId = openMaker(perp);
        openTaker(perp, OPEN_TAKER_CALLER, TAKER_HOLDER, TAKER_MARGIN, TAKER_LONG_PERP_DELTA);

        int256 marginBefore = position(perp, posId).margin;

        vm.prank(MAKER_HOLDER);
        perp.adjustMaker(posId, 0, 0, 0, 0);

        assertGt(position(perp, posId).margin, marginBefore);
    }

    function test_adjustMaker_reverts_MarginTooLow_on_excess_withdrawal() public {
        (, Perp perp,) = deployBeaconAndPerp();
        uint256 posId = openMaker(perp);

        vm.expectRevert(IPerp.MarginTooLow.selector);
        vm.prank(MAKER_HOLDER);
        perp.adjustMaker(posId, -196e6, 1, MAX_AMT0_IN, MAX_AMT1_IN);
    }

    function test_adjustMaker_reverts_MinAmtUnmet_on_remove() public {
        (, Perp perp,) = deployBeaconAndPerp();
        uint256 posId = openMaker(perp);

        vm.expectRevert(IPerp.MinAmtUnmet.selector);
        vm.prank(MAKER_HOLDER);
        perp.adjustMaker(posId, 0, -0.1e8, type(uint256).max, type(uint256).max);
    }
}
