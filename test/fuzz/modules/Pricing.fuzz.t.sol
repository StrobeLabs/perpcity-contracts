// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { Ownable } from "solady/src/auth/Ownable.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { WAD } from "src/libraries/Constants.sol";
import { Pricing } from "src/modules/Pricing.sol";

import { Defaults } from "../../utils/Defaults.sol";

/// @dev Fuzz coverage for the default index-anchored module. Inputs are bounded to uint128, the domain the
/// protocol can actually reach: PerpLogic casts the beacon index with toUint128 and the EMAs are stored as uint128.
contract PricingFuzzTest is Defaults {
    using FixedPointMathLib for uint256;

    uint256 internal constant MAX_PRICE = type(uint128).max;

    Pricing internal pricing;

    function setUp() public {
        createUsers();
        pricing = new Pricing(users.owner, MAX_PREMIUM_RATIO);
    }

    // Reverts

    function testFuzz_setMaxPremiumRatio_Reverts_MaxPremiumRatioTooHigh(uint256 ratio) public {
        ratio = bound(ratio, WAD, type(uint256).max);

        vm.expectRevert(Pricing.MaxPremiumRatioTooHigh.selector);
        vm.prank(users.owner);
        pricing.setMaxPremiumRatio(ratio);

        vm.expectRevert(Pricing.MaxPremiumRatioTooHigh.selector);
        new Pricing(users.owner, ratio);
    }

    function testFuzz_setMaxPremiumRatio_Reverts_Unauthorized(address caller) public {
        // a single excluded address is not a range `bound` can express
        vm.assume(caller != users.owner);

        vm.expectRevert(Ownable.Unauthorized.selector);
        vm.prank(caller);
        pricing.setMaxPremiumRatio(0.2e18);
    }

    // Happy paths

    /// @dev index * (1 - ratio) <= mark <= index * (1 + ratio), subject to flooring in maxPremium.
    function testFuzz_fairPrice_WithinIndexRelativeBounds(
        uint256 ratio,
        uint256 ammPrice,
        uint256 index,
        uint256 emaAmm,
        uint256 emaIndex
    )
        public
    {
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

    function testFuzz_fairPrice_MatchesClampedPremium(
        uint256 ratio,
        uint256 ammPrice,
        uint256 index,
        uint256 emaAmm,
        uint256 emaIndex
    )
        public
    {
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
    function testFuzz_fairPrice_IndependentOfAmmPrice(
        uint256 ratio,
        uint256 ammPriceA,
        uint256 ammPriceB,
        uint256 index,
        uint256 emaAmm,
        uint256 emaIndex
    )
        public
    {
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

    function testFuzz_fairPrice_ZeroRatioReturnsIndex(
        uint256 ammPrice,
        uint256 index,
        uint256 emaAmm,
        uint256 emaIndex
    )
        public
    {
        _setRatio(0);
        index = bound(index, 1, MAX_PRICE);

        assertEq(pricing.fairPrice(ammPrice, index, emaAmm, emaIndex), index, "zero ratio must pin the mark");
    }

    // Helpers

    function _setRatio(uint256 ratio) internal returns (uint256 bounded) {
        bounded = bound(ratio, 0, WAD - 1);
        vm.prank(users.owner);
        pricing.setMaxPremiumRatio(bounded);
    }
}
