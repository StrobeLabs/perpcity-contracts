// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {PerpFundingLogic} from "src/libraries/PerpFundingLogic.sol";
import {SignedFixedPointMathLib} from "src/libraries/SignedFixedPointMathLib.sol";
import {Cumulatives, FundingState, Position} from "src/libraries/Structs.sol";
import {MAX_SQRT_PRICE_X96, MIN_SQRT_PRICE_X96, Q96, Q128, Q192} from "src/libraries/Constants.sol";

contract PerpFundingLogicHarness {
    FundingState internal state;

    function changeLiquidity(uint160 sqrtPrice, uint160 sqrtLower, uint160 sqrtUpper, int128 liquidityDelta)
        external
        returns (int256)
    {
        return PerpFundingLogic.changeLiquidity(state, sqrtPrice, sqrtLower, sqrtUpper, liquidityDelta);
    }

    function fundingState() external view returns (FundingState memory) {
        return state;
    }

    function clearBase(int256 aggregateBaseX96, int256 positionBaseX96) external returns (int256 aggregateAfterX96) {
        state.baseX96 = aggregateBaseX96;
        PerpFundingLogic.clearBase(state, positionBaseX96);
        return state.baseX96;
    }

    function inventoryPerLiquidityX96(uint160 sqrtPrice, uint160 sqrtLower, uint160 sqrtUpper)
        external
        pure
        returns (int256)
    {
        return PerpFundingLogic.inventoryPerLiquidityX96(sqrtPrice, sqrtLower, sqrtUpper);
    }

    function inventoryChangeX96(uint160 sqrtBefore, uint160 sqrtAfter, uint128 liquidity)
        external
        pure
        returns (int256)
    {
        return PerpFundingLogic.inventoryChangeX96(sqrtBefore, sqrtAfter, liquidity);
    }

    function accrue(FundingState memory fundingState_, int256 fundingAccruedX96, uint160 sqrtPrice)
        external
        pure
        returns (Cumulatives memory cumulatives)
    {
        PerpFundingLogic.accrue(fundingState_, cumulatives, fundingAccruedX96, sqrtPrice);
    }
}

/// @dev Arithmetic properties for the fractional funding ledger. These target additivity and
/// protocol-favouring correction rounding independently of the higher-level market tests.
contract PerpFundingLogicFuzzTest is Test {
    using SignedFixedPointMathLib for int256;

    PerpFundingLogicHarness internal fragmented;
    PerpFundingLogicHarness internal consolidated;

    function setUp() public {
        fragmented = new PerpFundingLogicHarness();
        consolidated = new PerpFundingLogicHarness();
    }

    function test_clearBase_RemovesPositionBaseFromAggregate() public {
        int256 unit = int256(Q96);
        assertEq(fragmented.clearBase(10 * unit, 3 * unit), 7 * unit, "residual removed from aggregate");
    }

    /// forge-config: default.fuzz.runs = 256
    /// forge-config: ci.fuzz.runs = 100000
    function testFuzz_inventoryChangesTelescope(uint160 sqrtA, uint160 sqrtB, uint160 sqrtC, uint128 liquidity)
        public
        view
    {
        sqrtA = uint160(bound(sqrtA, MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96));
        sqrtB = uint160(bound(sqrtB, MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96));
        sqrtC = uint160(bound(sqrtC, MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96));
        liquidity = uint128(bound(liquidity, 0, type(uint96).max));

        int256 first = fragmented.inventoryChangeX96(sqrtA, sqrtB, liquidity);
        int256 second = fragmented.inventoryChangeX96(sqrtB, sqrtC, liquidity);
        int256 direct = fragmented.inventoryChangeX96(sqrtA, sqrtC, liquidity);

        assertEq(first + second, direct);
    }

    /// forge-config: default.fuzz.runs = 256
    /// forge-config: ci.fuzz.runs = 30000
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

        int256 fragmentedBase = fragmented.changeLiquidity(sqrtPrice, sqrtLower, sqrtUpper, deltaA)
            + fragmented.changeLiquidity(sqrtPrice, sqrtLower, sqrtUpper, deltaB);
        int256 consolidatedBase = consolidated.changeLiquidity(sqrtPrice, sqrtLower, sqrtUpper, totalDelta);

        assertEq(fragmentedBase, consolidatedBase);
        _assertFundingStateEq(fragmented.fundingState(), consolidated.fundingState());
    }

    /// forge-config: default.fuzz.runs = 256
    /// forge-config: ci.fuzz.runs = 30000
    function testFuzz_liquidityRoundTripClearsLedger(
        uint160 sqrtPrice,
        uint160 sqrtLower,
        uint160 sqrtUpper,
        uint96 liquidity
    ) public {
        (sqrtLower, sqrtPrice, sqrtUpper) = _orderedPrices(sqrtLower, sqrtPrice, sqrtUpper);
        int128 liquidityDelta = int128(uint128(liquidity));

        fragmented.changeLiquidity(sqrtPrice, sqrtLower, sqrtUpper, liquidityDelta);
        fragmented.changeLiquidity(sqrtPrice, sqrtLower, sqrtUpper, -liquidityDelta);

        FundingState memory state = fragmented.fundingState();
        assertEq(state.baseX96, 0);
        assertEq(state.inventoryX96, 0);
        assertEq(state.makerLiquidity, 0);
        assertEq(state.maxInventoryX96, 0);
    }

    /// forge-config: default.fuzz.runs = 256
    /// forge-config: ci.fuzz.runs = 100000
    function testFuzz_fundingCorrectionNeverCreatesAggregateClaim(
        int128 baseAtoms,
        int128 inventoryAtoms,
        int88 fundingAccruedX96,
        uint128 makerLiquidity,
        uint160 sqrtPrice
    ) public view {
        makerLiquidity = uint128(bound(makerLiquidity, 1, type(uint128).max));
        sqrtPrice = uint160(bound(sqrtPrice, MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96));
        FundingState memory state = FundingState({
            baseX96: int256(baseAtoms) * int256(Q96),
            inventoryX96: int256(inventoryAtoms) * int256(Q96),
            makerLiquidity: makerLiquidity,
            maxInventoryX96: 0
        });

        Cumulatives memory cumulatives = fragmented.accrue(state, fundingAccruedX96, sqrtPrice);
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
        assertEq(a.maxInventoryX96, b.maxInventoryX96);
    }
}
