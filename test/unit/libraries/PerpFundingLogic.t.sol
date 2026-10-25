// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { Test, stdError } from "forge-std/Test.sol";
import { Q96, Q128, Q192 } from "src/libraries/Constants.sol";
import { PerpFundingLogic } from "src/libraries/PerpFundingLogic.sol";
import { Cumulatives, FundingState } from "src/libraries/Structs.sol";

/// @dev Maker actions book liquidity; taker actions book base and swaps book inventory changes.
/// accrue (also reached by touch and module setters) reconciles their funding exposure.
/// Arithmetic belongs here; entry-point tests assert their own ledger deltas and settlements.
contract PerpFundingLogicTest is Test {
    FundingState internal state;

    // Happy paths

    function test_changeLiquidity_AddThenPartiallyRemoveBooksBothLedgers() public {
        // At sqrt(P)=1 in [0.5,2], ten units hold five perps of range inventory.
        PerpFundingLogic.changeLiquidity(state, uint160(Q96), uint160(Q96 / 2), uint160(2 * Q96), 10, -5);
        _assertState(-5 * int256(Q96), 5 * int256(Q96), 10);

        PerpFundingLogic.changeLiquidity(state, uint160(Q96), uint160(Q96 / 2), uint160(2 * Q96), -4, 2);
        _assertState(-3 * int256(Q96), 3 * int256(Q96), 6);
    }

    function test_changeLiquidity_ZeroLiquidityStillBooksRawPerpDelta() public {
        state = FundingState(-5 * int256(Q96), 5 * int256(Q96), 10);
        PerpFundingLogic.changeLiquidity(state, uint160(Q96), uint160(Q96 / 2), uint160(2 * Q96), 0, 2);
        _assertState(-3 * int256(Q96), 5 * int256(Q96), 10);
    }

    function test_inventory_ClampsAtBothRangeBoundaries() public pure {
        uint160 lower = uint160(Q96 / 2);
        uint160 upper = uint160(2 * Q96);
        int256 fullInventory = 3 * int256(Q96) / 2;
        assertEq(PerpFundingLogic.inventoryPerLiquidityX96(uint160(Q96 / 4), lower, upper), fullInventory);
        assertEq(PerpFundingLogic.inventoryPerLiquidityX96(lower, lower, upper), fullInventory);
        assertEq(PerpFundingLogic.inventoryPerLiquidityX96(uint160(Q96), lower, upper), int256(Q96) / 2);
        assertEq(PerpFundingLogic.inventoryPerLiquidityX96(upper, lower, upper), 0);
        assertEq(PerpFundingLogic.inventoryPerLiquidityX96(uint160(4 * Q96), lower, upper), 0);
    }

    function test_inventoryChange_HasAbsoluteMagnitudeAndDirection() public pure {
        assertEq(PerpFundingLogic.inventoryChangeX96(uint160(Q96), uint160(2 * Q96), 10), -5 * int256(Q96));
        assertEq(PerpFundingLogic.inventoryChangeX96(uint160(2 * Q96), uint160(Q96), 10), 5 * int256(Q96));
        assertEq(PerpFundingLogic.inventoryChangeX96(uint160(Q96), uint160(Q96), 10), 0);
    }

    function test_accrue_CorrectsExposureForBothFundingSignsWithPayerRounding() public pure {
        FundingState memory exposed = FundingState(2 * int256(Q96), -int256(Q96), 3);
        Cumulatives memory positive;
        positive.fundingX96 = 7 * int256(Q96);
        positive.fundingDivSqrtPX192 = 11 * int256(Q192);
        positive.fundingCorrectionX128 = 13;
        Cumulatives memory negative;
        negative.fundingX96 = 7 * int256(Q96);
        negative.fundingDivSqrtPX192 = 11 * int256(Q192);
        negative.fundingCorrectionX128 = 13;
        PerpFundingLogic.accrue(exposed, positive, int256(Q96), uint160(2 * Q96));
        assertEq(positive.fundingX96, 8 * int256(Q96));
        assertEq(positive.fundingDivSqrtPX192, 11 * int256(Q192) + int256(Q192 / 2));
        assertEq(positive.fundingCorrectionX128, 13 - int256(Q128 / 3));
        PerpFundingLogic.accrue(exposed, negative, -int256(Q96), uint160(2 * Q96));
        assertEq(negative.fundingX96, 6 * int256(Q96));
        assertEq(negative.fundingDivSqrtPX192, 11 * int256(Q192) - int256(Q192 / 2));
        assertEq(negative.fundingCorrectionX128, 13 + int256(Q128 / 3 + 1));
        Cumulatives memory remainder;
        PerpFundingLogic.accrue(FundingState(0, 1, 1), remainder, -1, uint160(Q96));
        assertEq(remainder.fundingCorrectionX128, 1);
    }

    function test_accrue_ZeroMakerLiquidityRequiresMatchedExposure() public {
        Cumulatives memory cumls = this.accrueWithoutMakers(0);
        assertEq(cumls.fundingX96, -int256(Q96));
        assertEq(cumls.fundingDivSqrtPX192, -int256(Q192 / 2));
        assertEq(cumls.fundingCorrectionX128, 0);

        vm.expectRevert(stdError.assertionError);
        this.accrueWithoutMakers(1);
        vm.expectRevert(stdError.assertionError);
        this.accrueWithoutMakers(-1);
    }

    // Helpers

    /// @dev Exposes accrual as an external call so expectRevert can catch the zero-liquidity panic.
    function accrueWithoutMakers(int256 exposureX96) external pure returns (Cumulatives memory cumls) {
        PerpFundingLogic.accrue(FundingState(exposureX96, 0, 0), cumls, -int256(Q96), uint160(2 * Q96));
    }

    function _assertState(int256 base, int256 inventory, uint256 liquidity) internal view {
        assertEq(state.baseX96, base);
        assertEq(state.inventoryX96, inventory);
        assertEq(state.makerLiquidity, liquidity);
    }
}
