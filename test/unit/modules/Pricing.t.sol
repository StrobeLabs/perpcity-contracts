// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {Pricing} from "../../../src/modules/Pricing.sol";
import {Q96, WAD} from "../../../src/libraries/Constants.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";

contract PricingTest is Test {
    using SafeCastLib for uint256;

    Pricing internal pricingModule;

    function setUp() public {
        pricingModule = new Pricing();
    }

    function test_fairPrice_matchesFormula() public view {
        // (index + emaAmm - emaIndex + amm) / 2 = (100 + 101 - 100 + 102) / 2 = 101.5
        uint256 fair =
            pricingModule.fairPrice(_q96Price(102e18), _q96Price(100e18), _q96Price(101e18), _q96Price(100e18));

        assertEq(fair, _q96Price(101.5e18));
    }

    /// @dev A negative EMA premium must be applied to the full numerator, not floored mid-calculation:
    ///      (100 + 0 - 150 + 250) / 2 = 100. Flooring (index + emaAmm - emaIndex) to zero first would
    ///      instead give (0 + 250) / 2 = 125.
    function test_fairPrice_appliesSignedPremiumBeforeFloor() public view {
        uint256 fair = pricingModule.fairPrice(_q96Price(250e18), _q96Price(100e18), _q96Price(0), _q96Price(150e18));

        assertEq(fair, _q96Price(100e18));
    }

    function test_fairPrice_floorsNegativeNumeratorToNonzero() public view {
        // (10 + 0 - 1000 + 10) / 2 is negative, so the mark price floors to the nonzero minimum
        uint256 fair = pricingModule.fairPrice(_q96Price(10e18), _q96Price(10e18), _q96Price(0), _q96Price(1000e18));

        assertEq(fair, 1);
    }

    function test_fairPrice_returnsNonzeroOnDegenerateInputs() public view {
        assertEq(pricingModule.fairPrice(0, 0, 0, 0), 1);
    }

    /// @dev The fair price matches the averaged formula and is always nonzero across the full input domain.
    ///      The three added terms are each bounded to type(uint256).max / 3 so their sum cannot overflow;
    ///      emaIndex is only subtracted and so is left unconstrained.
    function testFuzz_fairPrice_matchesFormulaAndNonzero(
        uint256 ammPrice,
        uint256 index,
        uint256 emaAmm,
        uint256 emaIndex
    ) public view {
        uint256 addendMax = type(uint256).max / 3;
        ammPrice = bound(ammPrice, 0, addendMax);
        index = bound(index, 0, addendMax);
        emaAmm = bound(emaAmm, 0, addendMax);

        uint256 fair = pricingModule.fairPrice(ammPrice, index, emaAmm, emaIndex);

        uint256 gross = index + emaAmm + ammPrice;
        uint256 expected = gross > emaIndex ? (gross - emaIndex) / 2 : 0;
        if (expected == 0) expected = 1;

        assertEq(fair, expected, "fair price must match the averaged formula");
        assertGt(fair, 0, "mark price must be nonzero");
    }

    function _q96Price(uint256 wadPrice) internal pure returns (uint128) {
        return (wadPrice * Q96 / WAD).toUint128();
    }
}
