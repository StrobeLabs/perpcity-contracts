// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {Pricing} from "../../mocks/Pricing.sol";
import {Pricing as PricingModule} from "../../../src/modules/Pricing.sol";
import {IPricing} from "../../../src/interfaces/modules/IPricing.sol";
import {WAD} from "../../../src/libraries/Constants.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";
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

/// @dev Fuzz coverage for the default index-anchored module. Inputs are bounded to uint128, the domain the
/// protocol can actually reach: PerpLogic casts the beacon index with toUint128 and the EMAs are stored as uint128.
contract PricingModuleFuzzTest is Test {
    using FixedPointMathLib for uint256;

    uint256 internal constant MAX_PRICE = type(uint128).max;

    address internal owner = makeAddr("owner");
    PricingModule internal pricing;

    function setUp() public {
        pricing = new PricingModule(owner, 0.1e18);
    }

    function _setRatio(uint256 ratio) internal returns (uint256 bounded) {
        bounded = bound(ratio, 0, WAD - 1);
        vm.prank(owner);
        pricing.setMaxPremiumRatio(bounded);
    }

    /// @dev index * (1 - ratio) <= mark <= index * (1 + ratio), subject to flooring in maxPremium.
    function testFuzz_fairPrice_withinIndexRelativeBounds(
        uint256 ratio,
        uint256 ammPrice,
        uint256 index,
        uint256 emaAmm,
        uint256 emaIndex
    ) public {
        uint256 bounded = _setRatio(ratio);
        ammPrice = bound(ammPrice, 0, MAX_PRICE);
        index = bound(index, 0, MAX_PRICE);
        emaAmm = bound(emaAmm, 0, MAX_PRICE);
        emaIndex = bound(emaIndex, 0, MAX_PRICE);

        uint256 mark = pricing.fairPrice(ammPrice, index, emaAmm, emaIndex);
        uint256 maxPremium = index.mulWad(bounded);

        assertGe(mark, index == 0 ? 1 : index - maxPremium, "mark below the index-relative lower bound");
        assertLe(mark, index == 0 ? 1 : index + maxPremium, "mark above the index-relative upper bound");
        assertGt(mark, 0, "mark price must be nonzero");
    }

    function testFuzz_fairPrice_matchesClampedPremium(
        uint256 ratio,
        uint256 ammPrice,
        uint256 index,
        uint256 emaAmm,
        uint256 emaIndex
    ) public {
        uint256 bounded = _setRatio(ratio);
        ammPrice = bound(ammPrice, 0, MAX_PRICE);
        index = bound(index, 0, MAX_PRICE);
        emaAmm = bound(emaAmm, 0, MAX_PRICE);
        emaIndex = bound(emaIndex, 0, MAX_PRICE);

        uint256 maxPremium = index.mulWad(bounded);
        uint256 expected = emaAmm >= emaIndex
            ? index + FixedPointMathLib.min(emaAmm - emaIndex, maxPremium)
            : index - FixedPointMathLib.min(emaIndex - emaAmm, maxPremium);
        if (expected == 0) expected = 1;

        assertEq(pricing.fairPrice(ammPrice, index, emaAmm, emaIndex), expected, "mark != index + clamped premium");
    }

    /// @dev The amm price is not an input, so it cannot move the mark.
    function testFuzz_fairPrice_independentOfAmmPrice(
        uint256 ratio,
        uint256 ammPriceA,
        uint256 ammPriceB,
        uint256 index,
        uint256 emaAmm,
        uint256 emaIndex
    ) public {
        _setRatio(ratio);
        index = bound(index, 0, MAX_PRICE);
        emaAmm = bound(emaAmm, 0, MAX_PRICE);
        emaIndex = bound(emaIndex, 0, MAX_PRICE);

        assertEq(
            pricing.fairPrice(ammPriceA, index, emaAmm, emaIndex),
            pricing.fairPrice(ammPriceB, index, emaAmm, emaIndex),
            "mark should depend only on index and the EMAs"
        );
    }

    function testFuzz_fairPrice_zeroRatioReturnsIndex(uint256 ammPrice, uint256 index, uint256 emaAmm, uint256 emaIndex)
        public
    {
        _setRatio(0);
        index = bound(index, 1, MAX_PRICE);

        assertEq(pricing.fairPrice(ammPrice, index, emaAmm, emaIndex), index, "zero ratio must pin the mark");
    }

    function testFuzz_setMaxPremiumRatio_revertsAtOrAboveWad(uint256 ratio) public {
        ratio = bound(ratio, WAD, type(uint256).max);

        vm.expectRevert(IPricing.MaxPremiumRatioTooHigh.selector);
        vm.prank(owner);
        pricing.setMaxPremiumRatio(ratio);

        vm.expectRevert(IPricing.MaxPremiumRatioTooHigh.selector);
        new PricingModule(owner, ratio);
    }

    function testFuzz_setMaxPremiumRatio_revertsUnauthorized(address caller) public {
        vm.assume(caller != owner);

        vm.expectRevert(Ownable.Unauthorized.selector);
        vm.prank(caller);
        pricing.setMaxPremiumRatio(0.2e18);
    }
}
