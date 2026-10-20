// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {BaseFuzz} from "../BaseFuzz.sol";
import {MIN_OPENING_MARGIN, USDC} from "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";

contract LiquidationFuzzTest is BaseFuzz {
    function testFuzz_liquidateTaker_Reverts_NotLiquidatableAtOpen(uint128 takerMargin, int256 perpDelta) public {
        takerMargin = uint128(_bound(uint256(takerMargin), uint256(MIN_OPENING_MARGIN) * 2, 50e6));
        perpDelta = _boundPerpDelta(perpDelta, 0.3e6);

        openMaker1();
        uint256 posId = openTaker(_takerParams(users.taker1, takerMargin, perpDelta));

        vm.prank(users.liquidator);
        vm.expectRevert(Errors.NotLiquidatable.selector);
        perp.liquidateTaker(posId, users.liquidationFeeRecipient, 1);
    }

    function testFuzz_liquidate_Reverts_NonexistentPosition(uint256 posId) public {
        posId = bound(posId, 1_000, type(uint64).max);

        vm.prank(users.liquidator);
        vm.expectRevert(Errors.PositionDoesNotExist.selector);
        perp.liquidateTaker(posId, users.liquidationFeeRecipient, 1);

        vm.prank(users.liquidator);
        vm.expectRevert(Errors.PositionDoesNotExist.selector);
        perp.liquidateMaker(posId, users.liquidationFeeRecipient, 1);
    }

    function testFuzz_backstopTaker_Reverts_HealthyPosition(uint128 takerMargin, int256 perpDelta) public {
        takerMargin = uint128(_bound(uint256(takerMargin), uint256(MIN_OPENING_MARGIN) * 5, 50e6));
        perpDelta = _boundPerpDelta(perpDelta, 0.2e6);

        openMaker1();
        uint256 posId = openTaker(_takerParams(users.taker1, takerMargin, perpDelta));

        deal(USDC, users.backstopper, 5e6);
        vm.prank(users.backstopper);
        vm.expectRevert(Errors.NotLiquidatable.selector);
        perp.backstopTaker(posId, 5e6, users.backstopper, EXPIRE_AFTER);
    }
}
