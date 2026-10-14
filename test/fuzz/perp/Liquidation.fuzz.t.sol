// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {BaseFuzz} from "../BaseFuzz.sol";
import {MIN_OPENING_MARGIN, USDC} from "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";

contract LiquidationFuzzTest is BaseFuzz {
    function testFuzz_taker_notLiquidatable_at_open(uint128 marginRaw, int256 perpDeltaRaw) public {
        uint128 takerMargin = uint128(_bound(uint256(marginRaw), uint256(MIN_OPENING_MARGIN) * 2, 50e6));
        int256 perpDelta = _boundPerpDelta(perpDeltaRaw, 0.3e6);

        openMaker1();
        (uint256 posId,) = _tryOpenTaker(perp, _takerParams(users.taker1, takerMargin, perpDelta));
        if (posId == 0) return;

        vm.prank(users.liquidator);
        vm.expectRevert(Errors.NotLiquidatable.selector);
        perp.liquidateTaker(posId, users.liquidationFeeRecipient, 1);
    }

    function testFuzz_liquidate_nonexistentPosition_reverts(uint256 posIdRaw) public {
        uint256 posId = bound(posIdRaw, 1_000, type(uint64).max);

        vm.prank(users.liquidator);
        vm.expectRevert(Errors.PositionDoesNotExist.selector);
        perp.liquidateTaker(posId, users.liquidationFeeRecipient, 1);

        vm.prank(users.liquidator);
        vm.expectRevert(Errors.PositionDoesNotExist.selector);
        perp.liquidateMaker(posId, users.liquidationFeeRecipient, 1);
    }

    function testFuzz_backstop_healthyPositionReverts(uint128 marginRaw, int256 perpDeltaRaw) public {
        uint128 takerMargin = uint128(_bound(uint256(marginRaw), uint256(MIN_OPENING_MARGIN) * 5, 50e6));
        int256 perpDelta = _boundPerpDelta(perpDeltaRaw, 0.2e6);

        openMaker1();
        (uint256 posId,) = _tryOpenTaker(perp, _takerParams(users.taker1, takerMargin, perpDelta));
        if (posId == 0) return;

        deal(USDC, users.backstopper, 5e6);
        vm.prank(users.backstopper);
        vm.expectRevert(Errors.NotLiquidatable.selector);
        perp.backstopTaker(posId, 5e6, users.backstopper, EXPIRE_AFTER);
    }
}
