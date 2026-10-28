// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { toBalanceDelta } from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import { Test } from "forge-std/Test.sol";
import { Q96 } from "src/libraries/Constants.sol";
import { PerpLogic } from "src/libraries/PerpLogic.sol";

/// @dev liquidateMaker and previewPosition value keeper rewards at the mark clamped into the maker range.
/// These exact examples own the fee-base arithmetic; maker actions treat it as given.
contract MakerMarkLiqFeeBaseTest is Test {
    // Happy paths

    function test_makerMarkLiqFeeBase_InRangePartial() public pure {
        // At sqrt(price)=1 in [0.5,2], 12 liquidity holds six perps and six USD.
        // Removing four returns two of each; inventory sets value on both sides of the removal.
        assertEq(
            PerpLogic.makerMarkLiqFeeBase(toBalanceDelta(-10, 0), uint160(Q96 / 2), uint160(2 * Q96), 12, 4, Q96), 4
        );
    }

    function test_makerMarkLiqFeeBase_MarkBelowRange() public pure {
        // At the lower bound twelve liquidity holds eighteen perps, worth four at the $0.25 mark.
        // Removing four leaves twelve perps worth three; PnL stays two after flooring.
        assertEq(
            PerpLogic.makerMarkLiqFeeBase(toBalanceDelta(-10, 0), uint160(Q96 / 2), uint160(2 * Q96), 12, 4, Q96 / 4), 1
        );
    }

    function test_makerMarkLiqFeeBase_FullRemovalUsesResidualTakerValue() public pure {
        // Value falls from twelve inventory units to the four-perp residual debt; PnL stays two.
        assertEq(
            PerpLogic.makerMarkLiqFeeBase(toBalanceDelta(-10, 0), uint160(Q96 / 2), uint160(2 * Q96), 12, 12, Q96), 8
        );
    }

    function test_makerMarkLiqFeeBase_ExcludesRemovalRoundingLoss() public pure {
        // Four liquidity values at four. Removing one pays zero of both tokens; the remaining
        // three value at two. The two-unit fall is entirely rounding loss, leaving a zero fee base.
        assertEq(PerpLogic.makerMarkLiqFeeBase(toBalanceDelta(-1, 0), uint160(Q96 / 2), uint160(2 * Q96), 4, 1, Q96), 0);
    }
}
