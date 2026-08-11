// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {Pricing} from "../../mocks/Pricing.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";

/// @notice Property tests for the index-anchored, bounded-premium mark (Mechanism A part 1 / Proposal 7):
///         `mark = index + clamp(emaAmm - emaIndex, ±index·maxPremiumRatio)`. The live AMM is not an input.
contract PricingFuzzTest is Test {
    using FixedPointMathLib for *;

    uint256 internal constant MAX_PRICE = type(uint128).max;
    uint256 internal constant RATIO = 0.1e18; // 10%

    Pricing internal pricing;

    function setUp() public {
        pricing = new Pricing(RATIO);
    }

    /// @dev Constructor accepts ratio == 0 and rejects >= 1e18.
    function test_constructor_boundsRatio() public {
        new Pricing(0);
        new Pricing(1e18 - 1);
        vm.expectRevert();
        new Pricing(1e18);
    }

    /// @dev The live AMM price is never an input to the mark: varying it leaves the mark unchanged.
    function testFuzz_fairPrice_independentOfAmmPrice(
        uint256 ammA,
        uint256 ammB,
        uint256 index,
        uint256 emaAmm,
        uint256 emaIndex
    ) public view {
        ammA = bound(ammA, 0, MAX_PRICE);
        ammB = bound(ammB, 0, MAX_PRICE);
        index = bound(index, 0, MAX_PRICE);
        emaAmm = bound(emaAmm, 0, MAX_PRICE);
        emaIndex = bound(emaIndex, 0, MAX_PRICE);

        assertEq(
            pricing.fairPrice(ammA, index, emaAmm, emaIndex),
            pricing.fairPrice(ammB, index, emaAmm, emaIndex),
            "mark must not depend on the live AMM price"
        );
    }

    /// @dev The mark stays within `index·[1 - ratio, 1 + ratio]` and is nonzero for a nonzero index.
    function testFuzz_fairPrice_boundedAroundIndex(uint256 index, uint256 emaAmm, uint256 emaIndex) public view {
        index = bound(index, 1, MAX_PRICE);
        emaAmm = bound(emaAmm, 0, MAX_PRICE);
        emaIndex = bound(emaIndex, 0, MAX_PRICE);

        uint256 mark = pricing.fairPrice(0, index, emaAmm, emaIndex);

        uint256 lo = index.mulWad(1e18 - RATIO);
        uint256 hi = index.mulWad(1e18 + RATIO);
        assertGe(mark, lo, "mark below index*(1-ratio)");
        assertLe(mark, hi, "mark above index*(1+ratio)");
        assertGt(mark, 0, "mark must be nonzero for a nonzero index");
    }

    /// @dev A premium inside the bound passes through untouched: mark == index + (emaAmm - emaIndex).
    function testFuzz_fairPrice_premiumPassthroughWhenInsideBound(uint256 index, uint256 rawPremium, bool positive)
        public
        view
    {
        index = bound(index, 1e6, MAX_PRICE / 2);
        uint256 maxPremium = index.mulWad(RATIO);
        rawPremium = bound(rawPremium, 0, maxPremium);

        uint256 emaIndex = index; // anchor emaIndex at index so emaAmm carries the whole basis
        uint256 emaAmm = positive ? emaIndex + rawPremium : emaIndex - rawPremium;
        uint256 expected = positive ? index + rawPremium : index - rawPremium;

        assertEq(pricing.fairPrice(0, index, emaAmm, emaIndex), expected, "in-bound premium not passed through");
    }

    /// @dev A premium beyond the bound is capped to exactly `index·ratio` on both sides.
    function testFuzz_fairPrice_premiumCappedWhenOutsideBound(uint256 index, uint256 excess, bool positive)
        public
        view
    {
        index = bound(index, 1e6, MAX_PRICE / 4);
        uint256 maxPremium = index.mulWad(RATIO);
        // Keep `maxPremium + excess <= emaIndex(=index)` so the negative-premium branch cannot underflow.
        excess = bound(excess, 1, index.mulWad(1e18 - RATIO));

        uint256 emaIndex = index;
        uint256 emaAmm = positive ? emaIndex + maxPremium + excess : emaIndex - maxPremium - excess;
        uint256 expected = positive ? index + maxPremium : index - maxPremium;

        assertEq(pricing.fairPrice(0, index, emaAmm, emaIndex), expected, "out-of-bound premium not capped");
    }

    /// @dev The mark is monotone non-decreasing in the basis `emaAmm - emaIndex` (raise emaAmm).
    function testFuzz_fairPrice_monotoneInBasis(uint256 index, uint256 emaAmm, uint256 bump, uint256 emaIndex)
        public
        view
    {
        index = bound(index, 0, MAX_PRICE);
        emaAmm = bound(emaAmm, 0, MAX_PRICE / 2);
        bump = bound(bump, 0, MAX_PRICE / 2);
        emaIndex = bound(emaIndex, 0, MAX_PRICE);

        uint256 lo = pricing.fairPrice(0, index, emaAmm, emaIndex);
        uint256 hi = pricing.fairPrice(0, index, emaAmm + bump, emaIndex);
        assertGe(hi, lo, "mark should not decrease as the basis rises");
    }

    /// @dev With ratio == 0 the mark is exactly the index regardless of the basis.
    function testFuzz_fairPrice_zeroRatioIsIndex(uint256 index, uint256 emaAmm, uint256 emaIndex) public {
        index = bound(index, 0, MAX_PRICE);
        emaAmm = bound(emaAmm, 0, MAX_PRICE);
        emaIndex = bound(emaIndex, 0, MAX_PRICE);

        Pricing zero = new Pricing(0);
        assertEq(zero.fairPrice(0, index, emaAmm, emaIndex), index, "zero-ratio mark must equal the index");
    }
}
