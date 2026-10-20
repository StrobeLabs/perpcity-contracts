// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {PerpFundingLogic} from "src/libraries/PerpFundingLogic.sol";
import {SignedFixedPointMathLib} from "src/libraries/SignedFixedPointMathLib.sol";
import {Cumulatives, FundingState} from "src/libraries/Structs.sol";
import {MAX_SQRT_PRICE_X96, MIN_SQRT_PRICE_X96, Q96, Q128, Q192} from "src/libraries/Constants.sol";

/// @dev Arithmetic properties for the fractional funding ledger. These target additivity and
/// protocol-favouring correction rounding independently of the higher-level market tests.
contract PerpFundingLogicFuzzTest is Test {
    using SignedFixedPointMathLib for int256;

    FundingState internal fragmented;
    FundingState internal consolidated;

    function testFuzz_inventoryChangesTelescope(uint160 sqrtA, uint160 sqrtB, uint160 sqrtC, uint128 liquidity)
        public
        pure
    {
        sqrtA = uint160(bound(sqrtA, MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96));
        sqrtB = uint160(bound(sqrtB, MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96));
        sqrtC = uint160(bound(sqrtC, MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96));
        liquidity = uint128(bound(liquidity, 0, type(uint96).max));

        int256 first = PerpFundingLogic.inventoryChangeX96(sqrtA, sqrtB, liquidity);
        int256 second = PerpFundingLogic.inventoryChangeX96(sqrtB, sqrtC, liquidity);
        int256 direct = PerpFundingLogic.inventoryChangeX96(sqrtA, sqrtC, liquidity);

        assertEq(first + second, direct);
    }

    function testFuzz_fragmentedLiquidityMatchesConsolidated(
        uint160 sqrtPrice,
        uint160 sqrtLower,
        uint160 sqrtUpper,
        uint96 liquidityA,
        uint96 liquidityB
    ) public {
        (sqrtLower, sqrtPrice, sqrtUpper) = _orderedPrices(sqrtLower, sqrtPrice, sqrtUpper);
        int128 deltaA = int128(uint128(liquidityA));
        int128 deltaB = int128(uint128(liquidityB));
        int128 totalDelta = int128(uint128(liquidityA) + uint128(liquidityB));

        PerpFundingLogic.changeLiquidity(fragmented, sqrtPrice, sqrtLower, sqrtUpper, deltaA, 0);
        PerpFundingLogic.changeLiquidity(fragmented, sqrtPrice, sqrtLower, sqrtUpper, deltaB, 0);
        PerpFundingLogic.changeLiquidity(consolidated, sqrtPrice, sqrtLower, sqrtUpper, totalDelta, 0);

        _assertFundingStateEq(fragmented, consolidated);
    }

    function testFuzz_liquidityRoundTripClearsLedger(
        uint160 sqrtPrice,
        uint160 sqrtLower,
        uint160 sqrtUpper,
        uint96 liquidity
    ) public {
        (sqrtLower, sqrtPrice, sqrtUpper) = _orderedPrices(sqrtLower, sqrtPrice, sqrtUpper);
        int128 liquidityDelta = int128(uint128(liquidity));

        PerpFundingLogic.changeLiquidity(fragmented, sqrtPrice, sqrtLower, sqrtUpper, liquidityDelta, 0);
        PerpFundingLogic.changeLiquidity(fragmented, sqrtPrice, sqrtLower, sqrtUpper, -liquidityDelta, 0);

        FundingState memory state = fragmented;
        assertEq(state.baseX96, 0);
        assertEq(state.inventoryX96, 0);
        assertEq(state.makerLiquidity, 0);
    }

    function testFuzz_fundingCorrectionNeverCreatesAggregateClaim(
        int128 baseAtoms,
        int128 inventoryAtoms,
        int88 fundingAccruedX96,
        uint128 makerLiquidity,
        uint160 sqrtPrice
    ) public pure {
        makerLiquidity = uint128(bound(makerLiquidity, 1, type(uint128).max));
        sqrtPrice = uint160(bound(sqrtPrice, MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96));
        FundingState memory state = FundingState({
            baseX96: int256(baseAtoms) * int256(Q96),
            inventoryX96: int256(inventoryAtoms) * int256(Q96),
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

    function _orderedPrices(uint160 a, uint160 b, uint160 c)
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
