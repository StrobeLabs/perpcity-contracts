// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {Cumulatives, Maker, MakerFunding, PerpStorage, Position, TickInfo} from "src/libraries/Structs.sol";
import {PerpLogic} from "src/libraries/PerpLogic.sol";
import {SignedFixedPointMathLib} from "src/libraries/SignedFixedPointMathLib.sol";
import {Q96, Q192} from "src/libraries/Constants.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";

contract PerpFundingMathTest is Test {
    using SignedFixedPointMathLib for int256;
    PerpStorage internal s;

    function test_makerFundingAccrued_BelowRangeScalesWithLiquidity() public pure {
        uint128 liquidity = 1e18;
        uint160 sqrtPriceLower = TickMath.getSqrtPriceAtTick(0);
        uint160 sqrtPriceUpper = TickMath.getSqrtPriceAtTick(60);
        Cumulatives memory cumls;
        Position memory pos;
        Maker memory maker;
        maker.liquidity = liquidity;
        MakerFunding memory makerFunding;
        makerFunding.belowX96 = int256(Q96);

        int256 inventoryBelowX96 =
            int256(uint256(liquidity)) * (int256(Q192 / sqrtPriceLower) - int256(Q192 / sqrtPriceUpper));
        int256 expected = inventoryBelowX96.sFullMulDiv(int256(Q96), Q192, true);

        assertEq(
            PerpLogic.makerFundingAccrued(cumls, pos, maker, makerFunding, sqrtPriceLower, sqrtPriceUpper),
            expected,
            "below-range funding must scale with liquidity"
        );
    }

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
        _assertMakerFunding(
            PerpLogic.makerCumlFunding(s, cumls, lowerTick, upperTick, lowerTick - 1, sqrtPriceUpper),
            MakerFunding(9 * q96, -4 * q192 + 3 * q96 * inverseSqrtUpper),
            "below range"
        );
        _assertMakerFunding(
            PerpLogic.makerCumlFunding(s, cumls, lowerTick, upperTick, upperTick, sqrtPriceUpper),
            MakerFunding(2 * q96, 4 * q192 - 3 * q96 * inverseSqrtUpper),
            "at upper boundary"
        );
    }

    function _assertMakerFunding(MakerFunding memory actual, MakerFunding memory expected, string memory context)
        internal
        pure
    {
        assertEq(actual.belowX96, expected.belowX96, string.concat(context, ": below"));
        assertEq(actual.withinInventoryX192, expected.withinInventoryX192, string.concat(context, ": within inventory"));
    }
}
