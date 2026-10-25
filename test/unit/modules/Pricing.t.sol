// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Ownable} from "solady/src/auth/Ownable.sol";
import {SafeCastLib} from "solady/src/utils/SafeCastLib.sol";
import {Q96, WAD} from "src/libraries/Constants.sol";
import {Pricing} from "src/modules/Pricing.sol";

import {Defaults} from "../../utils/Defaults.sol";

contract PricingTest is Defaults {
    using SafeCastLib for uint256;

    uint256 internal constant NEW_MAX_PREMIUM_RATIO = 0.2e18;

    Pricing internal pricingModule;

    // Every fairPrice case below uses a $100 index, so the 10% MAX_PREMIUM_RATIO bound is $10.

    function setUp() public {
        createUsers();
        pricingModule = new Pricing(users.owner, MAX_PREMIUM_RATIO);
    }

    // Reverts

    function test_constructor_Reverts_MaxPremiumRatioTooHigh() public {
        vm.expectRevert(Pricing.MaxPremiumRatioTooHigh.selector);
        new Pricing(users.owner, WAD);
    }

    function test_setMaxPremiumRatio_Reverts_Unauthorized() public {
        vm.expectRevert(Ownable.Unauthorized.selector);
        vm.prank(users.attacker);
        pricingModule.setMaxPremiumRatio(NEW_MAX_PREMIUM_RATIO);
    }

    function test_setMaxPremiumRatio_Reverts_MaxPremiumRatioTooHigh() public {
        vm.expectRevert(Pricing.MaxPremiumRatioTooHigh.selector);
        vm.prank(users.owner);
        pricingModule.setMaxPremiumRatio(WAD);
    }

    // Happy paths

    function test_constructor_SetsOwnerAndRatio() public view {
        assertEq(pricingModule.owner(), users.owner);
        assertEq(pricingModule.maxPremiumRatio(), MAX_PREMIUM_RATIO);
    }

    function test_constructor_AcceptsZeroRatio() public {
        Pricing pinned = new Pricing(users.owner, 0);
        assertEq(pinned.maxPremiumRatio(), 0);
    }

    function test_constructor_EmitsMaxPremiumRatioSet() public {
        vm.expectEmit(false, false, false, true);
        emit Pricing.MaxPremiumRatioSet(NEW_MAX_PREMIUM_RATIO);

        new Pricing(users.owner, NEW_MAX_PREMIUM_RATIO);
    }

    function test_setMaxPremiumRatio_UpdatesRatio() public {
        vm.expectEmit(address(pricingModule));
        emit Pricing.MaxPremiumRatioSet(NEW_MAX_PREMIUM_RATIO);

        vm.prank(users.owner);
        pricingModule.setMaxPremiumRatio(NEW_MAX_PREMIUM_RATIO);

        assertEq(pricingModule.maxPremiumRatio(), NEW_MAX_PREMIUM_RATIO);
    }

    function test_setMaxPremiumRatio_AcceptsHighestValidRatio() public {
        vm.prank(users.owner);
        pricingModule.setMaxPremiumRatio(WAD - 1);

        assertEq(pricingModule.maxPremiumRatio(), WAD - 1);
    }

    function test_setMaxPremiumRatio_FollowsCurrentOwner() public {
        uint256 beforeMark = _mark(90e18, 100e18, 130e18, 100e18);
        vm.prank(users.owner);
        pricingModule.transferOwnership(users.perpOwner);
        vm.expectRevert(Ownable.Unauthorized.selector);
        vm.prank(users.owner);
        pricingModule.setMaxPremiumRatio(NEW_MAX_PREMIUM_RATIO);
        assertEq(_mark(90e18, 100e18, 130e18, 100e18), beforeMark, "rejected owner changed mark");

        vm.expectEmit(address(pricingModule));
        emit Pricing.MaxPremiumRatioSet(NEW_MAX_PREMIUM_RATIO);
        vm.prank(users.perpOwner);
        pricingModule.setMaxPremiumRatio(NEW_MAX_PREMIUM_RATIO);
        assertEq(_mark(90e18, 100e18, 130e18, 100e18), _q96(120e18));
        assertEq(_mark(90e18, 100e18, 100e18, 100e18), _q96(100e18), "zero spread changed");
    }

    function test_fairPrice_ZeroPremiumReturnsIndex() public view {
        assertEq(_mark(90e18, 100e18, 100e18, 100e18), _q96(100e18));
    }

    function test_fairPrice_PassesThroughPositivePremiumInsideBound() public view {
        // emaAmm $103 vs emaIndex $100 is a +$3 premium, inside the +$10 bound
        assertEq(_mark(90e18, 100e18, 103e18, 100e18), _q96(103e18));
    }

    function test_fairPrice_PassesThroughNegativePremiumInsideBound() public view {
        // emaAmm $95 vs emaIndex $100 is a -$5 discount, inside the -$10 bound
        assertEq(_mark(90e18, 100e18, 95e18, 100e18), _q96(95e18));
    }

    function test_fairPrice_CapsPositivePremium() public view {
        // emaAmm $130 vs emaIndex $102 is a +$28 premium, capped to +$10
        assertEq(_mark(90e18, 100e18, 130e18, 102e18), _q96(110e18));
    }

    function test_fairPrice_CapsNegativePremium() public view {
        // emaAmm $75 vs emaIndex $100 is a -$25 discount, capped to -$10
        assertEq(_mark(90e18, 100e18, 75e18, 100e18), _q96(90e18));
    }

    function test_fairPrice_PreservesValuesExactlyAtBothBounds() public view {
        assertEq(_mark(90e18, 100e18, 110e18, 100e18), _q96(110e18));
        assertEq(_mark(90e18, 100e18, 90e18, 100e18), _q96(90e18));
    }

    /// @dev The amm price is not an input, so a swap cannot move the mark.
    function test_fairPrice_IgnoresAmmPrice() public view {
        uint256 expected = _q96(103e18);

        assertEq(_mark(90e18, 100e18, 103e18, 100e18), expected);
        assertEq(_mark(105e18, 100e18, 103e18, 100e18), expected);
        assertEq(_mark(110e18, 100e18, 103e18, 100e18), expected);
        assertEq(pricingModule.fairPrice(0, _q96(100e18), _q96(103e18), _q96(100e18)), expected);
        assertEq(pricingModule.fairPrice(type(uint256).max, _q96(100e18), _q96(103e18), _q96(100e18)), expected);
    }

    function test_fairPrice_ZeroRatioPinsMarkToIndex() public {
        vm.prank(users.owner);
        pricingModule.setMaxPremiumRatio(0);

        assertEq(_mark(90e18, 100e18, 130e18, 100e18), _q96(100e18));
        assertEq(_mark(90e18, 100e18, 70e18, 100e18), _q96(100e18));
    }

    /// @dev The ratio is read on every call, so an update moves the mark with the index and EMAs unchanged.
    function test_fairPrice_RatioUpdateChangesNextMarkWithUnchangedEmas() public {
        assertEq(_mark(90e18, 100e18, 130e18, 100e18), _q96(110e18));

        vm.prank(users.owner);
        pricingModule.setMaxPremiumRatio(0.25e18);

        assertEq(_mark(90e18, 100e18, 130e18, 100e18), _q96(125e18));
    }

    function test_fairPrice_ReturnsNonzeroOnDegenerateInputs() public view {
        assertEq(pricingModule.fairPrice(0, 0, 0, 0), 1);
        assertEq(pricingModule.fairPrice(_q96(90e18), 0, 0, _q96(1000e18)), 1);
    }

    // Helpers

    function _mark(uint256 ammPrice, uint256 index, uint256 emaAmm, uint256 emaIndex) internal view returns (uint256) {
        return pricingModule.fairPrice(_q96(ammPrice), _q96(index), _q96(emaAmm), _q96(emaIndex));
    }

    function _q96(uint256 wadPrice) internal pure returns (uint128) {
        return (wadPrice * Q96 / WAD).toUint128();
    }
}
