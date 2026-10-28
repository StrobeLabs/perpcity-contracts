// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { toBalanceDelta } from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import { Assertions } from "../../utils/Assertions.sol";

import { Test } from "forge-std/Test.sol";
import { Q96, Q128, Q192 } from "src/libraries/Constants.sol";
import { PerpLogic } from "src/libraries/PerpLogic.sol";
import { SignedFixedPointMathLib } from "src/libraries/SignedFixedPointMathLib.sol";
import { Cumulatives, Maker, MakerFunding, PerpStorage, Position, TickInfo } from "src/libraries/Structs.sol";

contract PerpLogicFundingMathTest is Test, Assertions {
    using SignedFixedPointMathLib for int256;
    PerpStorage internal s;

    // Happy paths

    function test_makerCumlFunding_ReconstructsBelowAndAtUpper() public {
        int24 lowerTick = 0;
        int24 upperTick = 60;
        int256 q96 = int256(Q96);
        int256 q192 = int256(Q192);
        Cumulatives memory cumls;
        cumls.fundingX96 = 11 * q96;
        cumls.fundingDivSqrtPX192 = 17 * q192;
        s.ticks[lowerTick] = TickInfo(2 * q96, 3 * q192, 0);
        s.ticks[upperTick] = TickInfo(5 * q96, 7 * q192, 0);

        uint160 sqrtPriceUpper = TickMath.getSqrtPriceAtTick(upperTick);
        int256 inverseSqrtUpper = int256(Q192 / sqrtPriceUpper);

        // withinInventoryX192 = divSqrtPriceWithin - within / sqrt(U), with (within, divSqrtPriceWithin) equal to
        // (-3 * q96, -4 * q192) below the range and (3 * q96, 4 * q192) at the upper boundary.
        assertEq(
            PerpLogic.makerCumlFunding(s, cumls, lowerTick, upperTick, lowerTick - 1, sqrtPriceUpper),
            MakerFunding(9 * q96, -4 * q192 + 3 * q96 * inverseSqrtUpper),
            "below range"
        );
        assertEq(
            PerpLogic.makerCumlFunding(s, cumls, lowerTick, upperTick, lowerTick, sqrtPriceUpper),
            MakerFunding(2 * q96, 7 * q192 - 4 * q96 * inverseSqrtUpper),
            "at lower boundary"
        );
        assertEq(
            PerpLogic.makerCumlFunding(s, cumls, lowerTick, upperTick, upperTick, sqrtPriceUpper),
            MakerFunding(2 * q96, 4 * q192 - 3 * q96 * inverseSqrtUpper),
            "at upper boundary"
        );
    }

    function test_makerFundingAccrued_BaseAndCorrectionRoundTowardPayer() public pure {
        Cumulatives memory cumls;
        Position memory pos;
        Maker memory maker;
        maker.liquidity = 3;
        pos.delta = toBalanceDelta(3, 0);
        pos.lastCumlFundingX96 = 7;
        maker.lastFundingCorrectionX128 = 11;
        MakerFunding memory checkpoint;
        cumls.fundingX96 = 7 + int256(Q96 / 2);
        cumls.fundingCorrectionX128 = 11 + int256(Q128 / 2);
        assertEq(PerpLogic.makerFundingAccrued(cumls, pos, maker, checkpoint, uint160(Q96), uint160(Q96)), 4);
        cumls.fundingX96 = 7 - int256(Q96 / 2);
        cumls.fundingCorrectionX128 = 11 - int256(Q128 / 2);
        assertEq(PerpLogic.makerFundingAccrued(cumls, pos, maker, checkpoint, uint160(Q96), uint160(Q96)), -2);
    }

    /// @dev The 2^260 intermediate product exceeds 256 bits, but dividing by Q96 leaves exactly 2^164.
    function test_makerFundingAccrued_BaseUsesFullPrecisionForBothSigns() public pure {
        Cumulatives memory cumls;
        cumls.fundingX96 = int256(1) << 140;
        Position memory pos;
        pos.delta = toBalanceDelta(int128(1) << 120, 0);
        Maker memory maker;
        maker.liquidity = 1;
        MakerFunding memory checkpoint;
        uint160 lower = TickMath.getSqrtPriceAtTick(0);
        uint160 upper = TickMath.getSqrtPriceAtTick(60);
        int256 expectedFunding = int256(1) << 164;

        assertEq(
            PerpLogic.makerFundingAccrued(cumls, pos, maker, checkpoint, lower, upper),
            expectedFunding,
            "positive base funding retains the full intermediate product"
        );
        cumls.fundingX96 = -cumls.fundingX96;
        assertEq(
            PerpLogic.makerFundingAccrued(cumls, pos, maker, checkpoint, lower, upper),
            -expectedFunding,
            "negative base funding retains the full intermediate product"
        );
    }

    /// @dev The 2^260 intermediate product exceeds 256 bits, but dividing by Q128 leaves exactly 2^132.
    function test_makerFundingAccrued_CorrectionUsesFullPrecisionForBothSigns() public pure {
        Cumulatives memory cumls;
        cumls.fundingCorrectionX128 = int256(1) << 140;
        Position memory pos;
        Maker memory maker;
        maker.liquidity = uint128(1) << 120;
        MakerFunding memory checkpoint;
        uint160 lower = TickMath.getSqrtPriceAtTick(0);
        uint160 upper = TickMath.getSqrtPriceAtTick(60);
        int256 expectedFunding = int256(1) << 132;

        assertEq(
            PerpLogic.makerFundingAccrued(cumls, pos, maker, checkpoint, lower, upper),
            expectedFunding,
            "positive funding correction retains the full intermediate product"
        );
        cumls.fundingCorrectionX128 = -cumls.fundingCorrectionX128;
        assertEq(
            PerpLogic.makerFundingAccrued(cumls, pos, maker, checkpoint, lower, upper),
            -expectedFunding,
            "negative funding correction retains the full intermediate product"
        );
    }
}
