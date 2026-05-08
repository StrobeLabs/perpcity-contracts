// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {Pricing} from "../../../src/modules/Pricing.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";

contract PricingFuzzTest is Test {
    using FixedPointMathLib for *;

    Pricing internal pricing;

    uint256 internal constant MAX_PRICE = type(uint128).max;

    function setUp() public {
        pricing = new Pricing();
    }

    function _bounds(uint256 a, uint256 b) internal pure returns (uint256 lo, uint256 hi) {
        return a <= b ? (a, b) : (b, a);
    }

    function testFuzz_fairPrice_betweenAmmAndDelta(uint256 ammPrice, uint256 index, uint256 emaAmm, uint256 emaIndex)
        public
        view
    {
        ammPrice = bound(ammPrice, 0, MAX_PRICE);
        index = bound(index, 0, MAX_PRICE);
        emaAmm = bound(emaAmm, 0, MAX_PRICE);
        emaIndex = bound(emaIndex, 0, MAX_PRICE);

        uint256 result = pricing.fairPrice(ammPrice, index, emaAmm, emaIndex);

        uint256 adjustedIndex = index + emaAmm;
        uint256 delta = adjustedIndex > emaIndex ? adjustedIndex - emaIndex : 0;
        (uint256 lo, uint256 hi) = _bounds(ammPrice, delta);

        assertGe(result, lo, "fairPrice below min(amm, delta)");
        assertLe(result, hi, "fairPrice above max(amm, delta)");
    }

    function testFuzz_fairPrice_zeroDeltaWhenIndexUndershoots(uint256 ammPrice, uint256 emaIndex) public view {
        ammPrice = bound(ammPrice, 0, MAX_PRICE);
        emaIndex = bound(emaIndex, 0, MAX_PRICE);

        uint256 result = pricing.fairPrice(ammPrice, 0, 0, emaIndex);

        assertEq(result, FixedPointMathLib.avg(ammPrice, 0), "delta should be zero when adjustedIndex < emaIndex");
    }

    function testFuzz_fairPrice_monotoneInAmmPrice(
        uint256 ammPrice,
        uint256 ammPriceHigher,
        uint256 index,
        uint256 emaAmm,
        uint256 emaIndex
    ) public view {
        ammPrice = bound(ammPrice, 0, MAX_PRICE / 2);
        ammPriceHigher = bound(ammPriceHigher, ammPrice, MAX_PRICE);
        index = bound(index, 0, MAX_PRICE);
        emaAmm = bound(emaAmm, 0, MAX_PRICE);
        emaIndex = bound(emaIndex, 0, MAX_PRICE);

        uint256 lo = pricing.fairPrice(ammPrice, index, emaAmm, emaIndex);
        uint256 hi = pricing.fairPrice(ammPriceHigher, index, emaAmm, emaIndex);

        assertGe(hi, lo, "fairPrice not monotone in ammPrice");
    }

    function testFuzz_fairPrice_monotoneInAdjustedIndex(
        uint256 ammPrice,
        uint256 index,
        uint256 emaAmm,
        uint256 bumpEma
    ) public view {
        ammPrice = bound(ammPrice, 0, MAX_PRICE);
        index = bound(index, 0, MAX_PRICE / 4);
        emaAmm = bound(emaAmm, 0, MAX_PRICE / 4);
        bumpEma = bound(bumpEma, 0, MAX_PRICE / 4);

        uint256 emaIndex = 0;
        uint256 lo = pricing.fairPrice(ammPrice, index, emaAmm, emaIndex);
        uint256 hi = pricing.fairPrice(ammPrice, index + bumpEma, emaAmm, emaIndex);

        assertGe(hi, lo, "fairPrice should not decrease when adjustedIndex grows above emaIndex");
    }

    function testFuzz_fairPrice_equalsAvgOfAmmAndDelta(
        uint256 ammPrice,
        uint256 index,
        uint256 emaAmm,
        uint256 emaIndex
    ) public view {
        ammPrice = bound(ammPrice, 0, MAX_PRICE);
        index = bound(index, 0, MAX_PRICE);
        emaAmm = bound(emaAmm, 0, MAX_PRICE);
        emaIndex = bound(emaIndex, 0, MAX_PRICE);

        uint256 result = pricing.fairPrice(ammPrice, index, emaAmm, emaIndex);

        uint256 adjustedIndex = index + emaAmm;
        uint256 delta = adjustedIndex > emaIndex ? adjustedIndex - emaIndex : 0;

        assertEq(result, FixedPointMathLib.avg(ammPrice, delta), "fairPrice != avg(amm, delta)");
    }
}
