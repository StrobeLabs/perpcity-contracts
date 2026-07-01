// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {Pricing} from "../../../src/modules/Pricing.sol";
import {Q96, WAD} from "../../../src/libraries/Constants.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";

contract PricingTest is Test {
    using SafeCastLib for uint256;
    using FixedPointMathLib for uint256;

    address internal constant OWNER = address(0xA11CE);
    uint256 internal constant MAX_DEVIATION_PERCENT = 0.05e18;

    Pricing internal pricingModule;

    function setUp() public {
        pricingModule = new Pricing(OWNER, MAX_DEVIATION_PERCENT);
    }

    function test_constructor_setsOwnerAndMaxDeviationPercent() public view {
        assertEq(pricingModule.owner(), OWNER);
        assertEq(pricingModule.maxDeviationPercent(), MAX_DEVIATION_PERCENT);
    }

    function test_constructor_revertsWhenMaxDeviationPercentTooHigh() public {
        vm.expectRevert(Pricing.MaxDeviationPercentTooHigh.selector);
        new Pricing(OWNER, WAD);
    }

    function test_setMaxDeviationPercent_updatesValue() public {
        vm.expectEmit(address(pricingModule));
        emit Pricing.MaxDeviationPercentSet(0.1e18);

        vm.prank(OWNER);
        pricingModule.setMaxDeviationPercent(0.1e18);

        assertEq(pricingModule.maxDeviationPercent(), 0.1e18);
    }

    function test_setMaxDeviationPercent_revertsWhenUnauthorized() public {
        vm.expectRevert(Ownable.Unauthorized.selector);
        pricingModule.setMaxDeviationPercent(0.1e18);
    }

    function test_setMaxDeviationPercent_revertsWhenTooHigh() public {
        vm.prank(OWNER);
        vm.expectRevert(Pricing.MaxDeviationPercentTooHigh.selector);
        pricingModule.setMaxDeviationPercent(WAD);
    }

    function test_fairPrice_matchesFormulaWithinBand() public view {
        // (index + emaAmm - emaIndex + amm) / 2 = (100 + 101 - 100 + 102) / 2 = 101.5
        uint256 fair =
            pricingModule.fairPrice(_q96Price(102e18), _q96Price(100e18), _q96Price(101e18), _q96Price(100e18));

        assertEq(fair, _q96Price(101.5e18));
    }

    function test_fairPrice_clampsToUpperBand() public view {
        // raw = (100 + 140) / 2 = 120, clamped to index * 1.05 = 105
        uint256 fair =
            pricingModule.fairPrice(_q96Price(140e18), _q96Price(100e18), _q96Price(100e18), _q96Price(100e18));

        assertEq(fair, _q96Price(105e18));
    }

    function test_fairPrice_clampsToLowerBand() public view {
        // raw = (100 + 50) / 2 = 75, clamped to index * 0.95 = 95
        uint256 fair =
            pricingModule.fairPrice(_q96Price(50e18), _q96Price(100e18), _q96Price(100e18), _q96Price(100e18));

        assertEq(fair, _q96Price(95e18));
    }

    function test_fairPrice_bandCatchesFlooredNegativePremium() public view {
        // premium-adjusted index floors at zero (110 < 200), so raw = (0 + 100) / 2 = 50;
        // the band keeps the mark anchored at index * 0.95 instead of halving it
        uint256 fair =
            pricingModule.fairPrice(_q96Price(100e18), _q96Price(100e18), _q96Price(10e18), _q96Price(200e18));

        assertEq(fair, _q96Price(95e18));
    }

    function test_fairPrice_zeroDeviationPinsToIndex() public {
        vm.prank(OWNER);
        pricingModule.setMaxDeviationPercent(0);

        uint256 fair =
            pricingModule.fairPrice(_q96Price(140e18), _q96Price(100e18), _q96Price(100e18), _q96Price(100e18));

        assertEq(fair, _q96Price(100e18));
    }

    function test_fairPrice_returnsNonzeroOnDegenerateInputs() public view {
        assertEq(pricingModule.fairPrice(0, 0, 0, 0), 1);
    }

    /// @dev The output is always inside the index-anchored band (and nonzero), for any inputs.
    function testFuzz_fairPrice_AlwaysInBandAndNonzero(
        uint128 ammPrice,
        uint128 index,
        uint128 emaAmm,
        uint128 emaIndex
    ) public view {
        uint256 fair = pricingModule.fairPrice(ammPrice, index, emaAmm, emaIndex);

        uint256 deviation = uint256(index).fullMulDiv(MAX_DEVIATION_PERCENT, WAD);
        uint256 lower = uint256(index) - deviation;
        uint256 upper = uint256(index) + deviation;

        assertGt(fair, 0, "mark price must be nonzero");
        assertGe(fair, lower == 0 ? 1 : lower, "mark price below the band");
        assertLe(fair, upper == 0 ? 1 : upper, "mark price above the band");
    }

    function _q96Price(uint256 wadPrice) internal pure returns (uint128) {
        return (wadPrice * Q96 / WAD).toUint128();
    }
}
