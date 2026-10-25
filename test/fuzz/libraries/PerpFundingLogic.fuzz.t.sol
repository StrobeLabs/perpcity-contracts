// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { Test } from "forge-std/Test.sol";
import { SafeCastLib } from "solady/src/utils/SafeCastLib.sol";
import { MAX_SQRT_PRICE_X96, MIN_SQRT_PRICE_X96, Q96, Q128, Q192 } from "src/libraries/Constants.sol";
import { PerpFundingLogic } from "src/libraries/PerpFundingLogic.sol";
import { SignedFixedPointMathLib } from "src/libraries/SignedFixedPointMathLib.sol";
import { Cumulatives, FundingState } from "src/libraries/Structs.sol";

/// @dev Arithmetic properties for the fractional funding ledger. These target additivity and
/// protocol-favouring correction rounding independently of the higher-level market tests.
contract PerpFundingLogicFuzzTest is Test {
    using SafeCastLib for *;
    using SignedFixedPointMathLib for int256;

    FundingState internal fragmented;
    FundingState internal consolidated;

    // Happy paths

    function testFuzz_changeLiquidity_FragmentedMatchesConsolidated(
        uint160 sqrtPrice,
        uint160 sqrtLower,
        uint160 sqrtUpper,
        uint96 liquidityA,
        int128 liquidityB
    )
        public
    {
        (sqrtLower, sqrtPrice, sqrtUpper) = _orderedPrices(sqrtLower, sqrtPrice, sqrtUpper);
        int128 deltaA = (liquidityA).toInt128();
        int128 deltaB =
            int128(bound(int256(liquidityB), -int256(uint256(liquidityA)), int256(uint256(type(uint96).max))));
        int128 totalDelta = deltaA + deltaB;

        PerpFundingLogic.changeLiquidity(fragmented, sqrtPrice, sqrtLower, sqrtUpper, deltaA, 0);
        PerpFundingLogic.changeLiquidity(fragmented, sqrtPrice, sqrtLower, sqrtUpper, deltaB, 0);
        PerpFundingLogic.changeLiquidity(consolidated, sqrtPrice, sqrtLower, sqrtUpper, totalDelta, 0);

        _assertFundingStateEq(fragmented, consolidated);
    }

    function testFuzz_accrue_FundingCorrectionNeverCreatesAggregateClaim(
        int88 baseAtoms,
        int256 inventoryX96,
        int256 fundingAccruedX96,
        uint128 makerLiquidity,
        uint160 sqrtPrice
    )
        public
        pure
    {
        inventoryX96 = bound(inventoryX96, -(int256(1) << 180), int256(1) << 180);
        fundingAccruedX96 = bound(fundingAccruedX96, -(int256(1) << 130), int256(1) << 130);
        makerLiquidity = uint128(bound(makerLiquidity, 1, type(uint128).max));
        sqrtPrice = uint160(bound(sqrtPrice, MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96));
        FundingState memory state = FundingState({
            baseX96: int256(baseAtoms) * int256(Q96),
            inventoryX96: inventoryX96,
            makerLiquidity: makerLiquidity
        });

        Cumulatives memory cumulatives;
        PerpFundingLogic.accrue(state, cumulatives, fundingAccruedX96, sqrtPrice);
        int256 exposureX96 = state.baseX96 + state.inventoryX96;
        int256 unpairedAssessment = exposureX96.sFullMulDiv(fundingAccruedX96, Q192, true);
        int256 makerCorrection =
            int256(uint256(makerLiquidity)).sFullMulDiv(cumulatives.fundingCorrectionX128, Q128, true);

        assertGe(unpairedAssessment + makerCorrection, 0);
    }

    /// @dev This bounded domain keeps the exact rational numerator below 2^240, so the oracle uses native
    /// quotient/remainder arithmetic rather than the signed full-precision helper used by production.
    function testFuzz_accrue_MatchesIndependentTransformAndDirectedCorrection(
        int32 baseAtoms,
        int128 inventoryX96,
        int128 fundingAccruedX96,
        uint128 makerLiquidity,
        uint160 sqrtPrice
    ) public pure {
        inventoryX96 = int128(bound(inventoryX96, -(int256(1) << 110), int256(1) << 110));
        fundingAccruedX96 = int128(bound(fundingAccruedX96, -(int256(1) << 110), int256(1) << 110));
        makerLiquidity = uint128(bound(makerLiquidity, 1, type(uint128).max));
        sqrtPrice = uint160(bound(sqrtPrice, MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96));
        FundingState memory ledger = FundingState(int256(baseAtoms) * int256(Q96), inventoryX96, makerLiquidity);
        Cumulatives memory cumls;
        cumls.fundingX96 = 17;
        cumls.fundingDivSqrtPX192 = 23;
        cumls.fundingCorrectionX128 = 31;

        PerpFundingLogic.accrue(ledger, cumls, fundingAccruedX96, sqrtPrice);

        assertEq(cumls.fundingX96, 17 + int256(fundingAccruedX96), "funding integral");
        assertEq(
            cumls.fundingDivSqrtPX192,
            23 + int256(fundingAccruedX96) * int256(Q192 / sqrtPrice),
            "integral uses the same quantized reciprocal as inventory"
        );
        int256 numerator = -(ledger.baseX96 + ledger.inventoryX96) * int256(fundingAccruedX96);
        int256 denominator = int256(uint256(makerLiquidity) << 64);
        int256 expected = numerator / denominator;
        if (numerator > 0 && numerator % denominator != 0) ++expected;
        assertEq(cumls.fundingCorrectionX128 - 31, expected, "one rational ceiling, both signs");
        int256 error = expected * denominator - numerator;
        assertGe(error, 0, "correction never rounds toward a receiver");
        assertLt(error, denominator, "correction is the least payer-rounded integer");
    }

    // Helpers

    function _orderedPrices(
        uint160 a,
        uint160 b,
        uint160 c
    )
        internal
        pure
        returns (uint160 lower, uint160 price, uint160 upper)
    {
        a = uint160(bound(a, MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96 - 2));
        b = uint160(bound(b, uint256(a) + 1, MAX_SQRT_PRICE_X96 - 1));
        c = uint160(bound(c, uint256(b) + 1, MAX_SQRT_PRICE_X96));
        return (a, b, c);
    }

    function _assertFundingStateEq(FundingState memory a, FundingState memory b) internal pure {
        assertEq(a.baseX96, b.baseX96);
        assertEq(a.inventoryX96, b.inventoryX96);
        assertEq(a.makerLiquidity, b.makerLiquidity);
    }
}
