// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { PerpLiquidationLogic } from "src/libraries/PerpLiquidationLogic.sol";

contract HealthRatioFuzzTest is Test {
    // Happy paths

    function testFuzz_healthImproved_MatchesOracle(
        int256 equityBefore,
        uint256 valBefore,
        int256 equityAfter,
        uint256 valAfter
    )
        public
        pure
    {
        bool improved;
        if (equityBefore < 0 && equityAfter >= 0) {
            improved = true;
        } else if (equityBefore >= 0 && equityAfter < 0) {
            improved = false;
        } else {
            uint256 afterDen = valAfter == 0 ? 1 : valAfter;
            uint256 beforeDen = valBefore == 0 ? 1 : valBefore;
            int256 cmp;
            if (equityAfter >= 0) {
                cmp = _cmpProducts(uint256(equityAfter), beforeDen, uint256(equityBefore), afterDen);
            } else {
                cmp = _cmpProducts(
                    FixedPointMathLib.abs(equityAfter), beforeDen, FixedPointMathLib.abs(equityBefore), afterDen
                );
                cmp = -cmp;
            }
            improved = cmp > 0;
        }

        assertEq(PerpLiquidationLogic.healthImproved(equityBefore, valBefore, equityAfter, valAfter), improved);
    }

    // Helpers

    function _mul256x256(
        uint256 a,
        uint256 b
    )
        internal
        pure
        returns (uint256 lo0, uint256 lo1, uint256 hi0, uint256 hi1)
    {
        uint256 a0 = uint128(a);
        uint256 a1 = a >> 128;
        uint256 b0 = uint128(b);
        uint256 b1 = b >> 128;

        uint256 p00 = a0 * b0;
        uint256 p01 = a0 * b1;
        uint256 p10 = a1 * b0;
        uint256 p11 = a1 * b1;

        lo0 = uint128(p00);
        uint256 limb1 = (p00 >> 128) + uint128(p01) + uint128(p10);
        lo1 = uint128(limb1);
        uint256 limb2 = (p01 >> 128) + (p10 >> 128) + uint128(p11) + (limb1 >> 128);
        hi0 = uint128(limb2);
        hi1 = (p11 >> 128) + (limb2 >> 128);
    }

    function _cmpProducts(uint256 a, uint256 b, uint256 x, uint256 y) internal pure returns (int256) {
        (uint256 a0, uint256 a1, uint256 a2, uint256 a3) = _mul256x256(a, b);
        (uint256 x0, uint256 x1, uint256 x2, uint256 x3) = _mul256x256(x, y);
        if (a3 != x3) return a3 > x3 ? int256(1) : int256(-1);
        if (a2 != x2) return a2 > x2 ? int256(1) : int256(-1);
        if (a1 != x1) return a1 > x1 ? int256(1) : int256(-1);
        if (a0 != x0) return a0 > x0 ? int256(1) : int256(-1);
        return 0;
    }
}
