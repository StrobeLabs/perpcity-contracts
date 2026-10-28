// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { Q96, WAD } from "src/libraries/Constants.sol";
import { PriceImpact } from "src/modules/PriceImpact.sol";

import { Defaults } from "../../utils/Defaults.sol";

/// @dev Fuzz coverage for the default mark-anchored module. The pricing module's premium never exceeds the index and
/// the index is cast to uint128, so twice uint128 covers every mark the protocol can reach.
contract PriceImpactFuzzTest is Defaults {
    using FixedPointMathLib for uint256;

    uint256 internal constant MAX_MARK = 2 * uint256(type(uint128).max);

    PriceImpact internal priceImpact;

    function setUp() public {
        createUsers();
        priceImpact = new PriceImpact(users.owner, PRICE_IMPACT_BOUND);
    }

    // Reverts

    function testFuzz_setPriceImpactBound_Reverts_PriceImpactBoundTooHigh(uint256 bound_) public {
        bound_ = bound(bound_, WAD, type(uint256).max);

        vm.expectRevert(PriceImpact.PriceImpactBoundTooHigh.selector);
        vm.prank(users.owner);
        priceImpact.setPriceImpactBound(bound_);
    }

    // Happy paths

    /// @dev A reverting price-impact module bricks every swap in its market, so the band has to be defined across the
    /// whole reachable domain: any bound the setter accepts, against any mark the pricing module can return.
    function testFuzz_sqrtPriceBounds_NeverRevertsAndNeverInverts(uint256 bound_, uint256 mark) public {
        _setBound(bound_);
        mark = bound(mark, 0, MAX_MARK);

        (uint256 sqrtMin, uint256 sqrtMax) = priceImpact.sqrtPriceBounds(0, 0, 0, 0, mark);

        assertLe(sqrtMin, sqrtMax, "band must not invert");
        assertLe(sqrtMin, mark.mulSqrt(Q96), "band must not start above the mark");
        assertGe(sqrtMax, mark.mulSqrt(Q96), "band must not end below the mark");
    }

    /// @dev Core compares sqrt prices, so the band only means what it says if squaring it back lands on the intended
    /// price. Both bounds must floor: flooring the upper bound only tightens it, and flooring the lower one loosens
    /// it by strictly less than the next representable sqrt price. Rounding up on either side would hand a swap a
    /// sliver of room outside the configured band.
    function testFuzz_sqrtPriceBounds_SquareBackIntoTheConfiguredBand(uint256 bound_, uint256 mark) public {
        bound_ = _setBound(bound_);
        mark = bound(mark, WAD, MAX_MARK);

        (uint256 sqrtMin, uint256 sqrtMax) = priceImpact.sqrtPriceBounds(0, 0, 0, 0, mark);
        uint256 lower = mark.mulWad(WAD - bound_);
        uint256 upper = mark.mulWad(WAD + bound_);

        assertLe(sqrtMin * sqrtMin, lower * Q96, "lower bound rounded up past its price");
        assertLe(sqrtMax * sqrtMax, upper * Q96, "upper bound rounded up past its price");
        assertGt((sqrtMin + 1) * (sqrtMin + 1), lower * Q96, "lower bound is more than a sqrt wei loose");
        assertGt((sqrtMax + 1) * (sqrtMax + 1), upper * Q96, "upper bound is more than a sqrt wei tight");
    }

    /// @dev The band travels with the mark and only with the mark. This is what makes it a fair-value anchor instead
    /// of something a trader can walk by pushing the amm.
    function testFuzz_sqrtPriceBounds_MonotoneInTheMark(uint256 bound_, uint256 lowMark, uint256 bump) public {
        _setBound(bound_);
        lowMark = bound(lowMark, 0, MAX_MARK / 2);
        uint256 highMark = lowMark + bound(bump, 0, MAX_MARK / 2);

        (uint256 lowMin, uint256 lowMax) = priceImpact.sqrtPriceBounds(0, 0, 0, 0, lowMark);
        (uint256 highMin, uint256 highMax) = priceImpact.sqrtPriceBounds(0, 0, 0, 0, highMark);

        assertGe(highMin, lowMin, "lower bound must be monotone in the mark");
        assertGe(highMax, lowMax, "upper bound must be monotone in the mark");
    }

    /// @dev Nothing may narrow the accepted range except the owner lowering the bound, and a raise may only widen it.
    function testFuzz_sqrtPriceBounds_MonotoneInTheBound(uint256 low, uint256 high, uint256 mark) public {
        low = bound(low, 0, WAD - 1);
        high = bound(high, low, WAD - 1);
        mark = bound(mark, 0, MAX_MARK);

        _setBound(low);
        (uint256 narrowMin, uint256 narrowMax) = priceImpact.sqrtPriceBounds(0, 0, 0, 0, mark);

        _setBound(high);
        (uint256 wideMin, uint256 wideMax) = priceImpact.sqrtPriceBounds(0, 0, 0, 0, mark);

        assertLe(wideMin, narrowMin, "a wider bound must not raise the floor");
        assertGe(wideMax, narrowMax, "a wider bound must not lower the ceiling");
    }

    /// @dev The bound is strictly below WAD, so a nonzero mark never yields a zero floor and no swap can drive the
    /// pool price to nothing.
    function testFuzz_sqrtPriceBounds_NonzeroMarkKeepsAPositiveFloor(uint256 bound_, uint256 mark) public {
        _setBound(bound_);
        mark = bound(mark, WAD, MAX_MARK);

        (uint256 sqrtMin,) = priceImpact.sqrtPriceBounds(0, 0, 0, 0, mark);

        assertGt(sqrtMin, 0, "band floor must stay above zero for a nonzero mark");
    }

    function testFuzz_sqrtPriceBounds_ZeroBoundPinsTheBandToTheMark(uint256 mark) public {
        _setBound(0);
        mark = bound(mark, 0, MAX_MARK);

        (uint256 sqrtMin, uint256 sqrtMax) = priceImpact.sqrtPriceBounds(0, 0, 0, 0, mark);

        assertEq(sqrtMin, sqrtMax, "a zero bound must collapse the band onto the mark");
        assertEq(sqrtMin, mark.mulSqrt(Q96), "collapsed band must sit on the mark");
    }

    // Helpers

    function _setBound(uint256 bound_) internal returns (uint256) {
        bound_ = bound(bound_, 0, WAD - 1);
        vm.prank(users.owner);
        priceImpact.setPriceImpactBound(bound_);
        return bound_;
    }
}
