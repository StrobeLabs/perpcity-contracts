// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {PhysicalCapacityTestBase} from "../../utils/PhysicalCapacityTestBase.sol";
import {USDC} from "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import "src/libraries/Structs.sol";

contract PhysicalCapacityBoundaryTest is PhysicalCapacityTestBase {
    function test_openTaker_Reverts_LongAtShortCloseBoundary() public {
        (, uint256[3] memory takerIds) = _openShortBoundary();
        OpenInterest memory beforeOi = perp.openInterest();
        OpenTakerParams memory params = _takerParams(users.taker2, FUZZ_TAKER_MARGIN, 144846);
        deal(USDC, users.taker2, params.margin);

        vm.expectRevert(Errors.ShortCloseCapacityExceeded.selector);
        vm.prank(users.taker2);
        perp.openTaker(params);

        assertEq(perp.openInterest().short, beforeOi.short);
        assertEq(perp.openInterest().long, 0);
        assertEq(perp.nextPosId(), takerIds[2] + 1);
    }

    function test_adjustMaker_Reverts_RemovalAtShortCloseBoundary() public {
        (uint256[2] memory makerIds,) = _openShortBoundary();
        for (uint256 i; i < makerIds.length; ++i) {
            uint128 liquidity = perp.makerDetails(makerIds[i]).liquidity;
            AdjustMakerParams memory params = _removeParams(makerIds[i], liquidity / 10);
            address holder = perp.positionOwner(makerIds[i]);

            vm.expectRevert(Errors.ShortCloseCapacityExceeded.selector);
            vm.prank(holder);
            perp.adjustMaker(params);
            assertEq(perp.makerDetails(makerIds[i]).liquidity, liquidity, "failed removal must preserve depth");
        }
    }

    function test_adjustTaker_Reverts_ShortCloseBoundaryDust_ThenClosesAfterRepair() public {
        (, uint256[3] memory takerIds) = _openShortBoundary();
        _closeFull(takerIds[0]);
        _closeFull(takerIds[1]);
        uint128 shortOi = perp.openInterest().short;
        AdjustTakerParams memory params = _closeParams(takerIds[2]);
        address holder = perp.positionOwner(takerIds[2]);

        vm.expectRevert(Errors.InsufficientLiquidityToFill.selector);
        vm.prank(holder);
        perp.adjustTaker(params);
        assertEq(perp.openInterest().short, shortOi, "failed full close must preserve OI");
        assertEq(perp.positionOwner(takerIds[2]), holder);

        _repairShortCloseDust();
        _closeFull(takerIds[2]);
        assertEq(perp.positionOwner(takerIds[2]), address(0));
        _assertNoOi();
    }

    function test_liquidateTaker_shortCloseBoundaryDustWritesOffResidual() public {
        (, uint256[3] memory takerIds) = _openShortBoundary();
        _closeFull(takerIds[0]);
        _closeFull(takerIds[1]);
        uint128 amount = fullTakerAmount(takerIds[2]);
        // Make the remaining short's mark equity negative without changing the AMM's exhausted buy depth.
        updateBeacon(INITIAL_INDEX * 10);
        perp.touch();
        assertLt(perp.previewPosition(takerIds[2]).equity, 0);

        vm.recordLogs();
        vm.prank(users.liquidator);
        perp.liquidateTaker(takerIds[2], users.liquidationFeeRecipient, amount);
        SwapResult memory sr = swapResultFromTakerClosed(vm.getRecordedLogs());
        assertGt(sr.delta.amount0(), 0);
        uint128 filled = uint128(sr.delta.amount0());
        assertLt(filled, amount, "setup must leave a real unfilled residual");
        assertLe(amount - filled, MAX_CLOSE_DUST, "only bounded rounding dust may be written off");
        assertEq(perp.positionOwner(takerIds[2]), address(0));
        _assertNoOi();
    }
}
