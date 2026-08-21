// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";
import {PriceImpact} from "../../../src/modules/PriceImpact.sol";
import {Q96, WAD} from "../../../src/libraries/Constants.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";

contract PriceImpactTest is Test {
    using FixedPointMathLib for uint256;

    /// @dev Every band case below uses a $100 mark, so the 10% bound spans $90 to $110.
    uint256 internal constant PRICE_IMPACT_BOUND = 0.1e18;

    address internal owner = makeAddr("owner");
    PriceImpact internal priceImpact;

    event PriceImpactBoundSet(uint256 priceImpactBound);

    function setUp() public {
        priceImpact = new PriceImpact(owner, PRICE_IMPACT_BOUND);
    }

    /* CONFIGURATION */

    function test_constructor_SetsOwnerAndBound() public view {
        assertEq(priceImpact.owner(), owner);
        assertEq(priceImpact.priceImpactBound(), PRICE_IMPACT_BOUND);
    }

    function test_constructor_AcceptsZeroBound() public {
        PriceImpact pinned = new PriceImpact(owner, 0);
        assertEq(pinned.priceImpactBound(), 0);
    }

    function test_constructor_EmitsPriceImpactBoundSet() public {
        vm.expectEmit(false, false, false, true);
        emit PriceImpactBoundSet(0.25e18);

        new PriceImpact(owner, 0.25e18);
    }

    function test_constructor_Reverts_PriceImpactBoundTooHigh() public {
        vm.expectRevert(PriceImpact.PriceImpactBoundTooHigh.selector);
        new PriceImpact(owner, WAD);

        vm.expectRevert(PriceImpact.PriceImpactBoundTooHigh.selector);
        new PriceImpact(owner, WAD + 1);
    }

    function test_setPriceImpactBound() public {
        vm.expectEmit(address(priceImpact));
        emit PriceImpactBoundSet(0.2e18);

        vm.prank(owner);
        priceImpact.setPriceImpactBound(0.2e18);

        assertEq(priceImpact.priceImpactBound(), 0.2e18);
    }

    function test_setPriceImpactBound_Reverts_Unauthorized() public {
        vm.expectRevert(Ownable.Unauthorized.selector);
        priceImpact.setPriceImpactBound(0.2e18);
    }

    function test_setPriceImpactBound_Reverts_PriceImpactBoundTooHigh() public {
        vm.expectRevert(PriceImpact.PriceImpactBoundTooHigh.selector);
        vm.prank(owner);
        priceImpact.setPriceImpactBound(WAD);

        vm.expectRevert(PriceImpact.PriceImpactBoundTooHigh.selector);
        vm.prank(owner);
        priceImpact.setPriceImpactBound(WAD + 1);
    }

    /* BAND */

    function test_sqrtPriceBounds_CentresTheBandOnTheMark() public view {
        (uint256 sqrtMin, uint256 sqrtMax) = _bounds(50e18, 100e18, 50e18, 100e18);

        assertEq(sqrtMin, _sqrt(90e18), "lower bound is not mark * (1 - bound)");
        assertEq(sqrtMax, _sqrt(110e18), "upper bound is not mark * (1 + bound)");
    }

    /// @dev The point of the change: nothing that follows the amm can move the band.
    function test_sqrtPriceBounds_IgnoresAmmIndexAndEmas() public view {
        uint256 expectedMin = _sqrt(90e18);
        uint256 expectedMax = _sqrt(110e18);

        (uint256 sqrtMin, uint256 sqrtMax) = _bounds(50e18, 100e18, 50e18, 100e18);
        _assertBand(sqrtMin, sqrtMax, expectedMin, expectedMax);

        (sqrtMin, sqrtMax) = _bounds(1e18, 1e18, 1e18, 1e18);
        _assertBand(sqrtMin, sqrtMax, expectedMin, expectedMax);

        (sqrtMin, sqrtMax) = _bounds(1000e18, 4e18, 900e18, 7e18);
        _assertBand(sqrtMin, sqrtMax, expectedMin, expectedMax);

        (sqrtMin, sqrtMax) =
            priceImpact.sqrtPriceBounds(type(uint256).max, type(uint128).max, type(uint128).max, 0, _q96(100e18));
        _assertBand(sqrtMin, sqrtMax, expectedMin, expectedMax);
    }

    function test_sqrtPriceBounds_MovesWithTheMark() public view {
        (uint256 lowMin, uint256 lowMax) = _bounds(50e18, 100e18, 50e18, 100e18);
        (uint256 highMin, uint256 highMax) = _boundsAtMark(150e18);

        assertEq(highMin, _sqrt(135e18), "lower bound did not follow the mark");
        assertEq(highMax, _sqrt(165e18), "upper bound did not follow the mark");
        assertGt(highMin, lowMin, "band centre is not monotone in the mark");
        assertGt(highMax, lowMax, "band centre is not monotone in the mark");
    }

    function test_sqrtPriceBounds_ZeroBoundPinsTheBandToTheMark() public {
        vm.prank(owner);
        priceImpact.setPriceImpactBound(0);

        (uint256 sqrtMin, uint256 sqrtMax) = _boundsAtMark(100e18);

        assertEq(sqrtMin, _sqrt(100e18));
        assertEq(sqrtMax, _sqrt(100e18));
    }

    /// @dev The widest allowed bound still floors the band above zero.
    function test_sqrtPriceBounds_WidestBoundKeepsTheLowerBoundPositive() public {
        vm.prank(owner);
        priceImpact.setPriceImpactBound(WAD - 1);

        (uint256 sqrtMin, uint256 sqrtMax) = _boundsAtMark(100e18);

        assertGt(sqrtMin, 0, "the widest allowed band must still floor above zero");
        assertLt(sqrtMin, _sqrt(1e18), "the floor should collapse to a vanishing fraction of the $100 mark");
        assertApproxEqRel(sqrtMax, _sqrt(200e18), 0.000001e18, "the ceiling should approach twice the mark");
    }

    /// @dev The bound is read on every call, so an update reprices the band for a mark that has not moved.
    function test_sqrtPriceBounds_BoundUpdateMovesTheBandWithAnUnchangedMark() public {
        vm.prank(owner);
        priceImpact.setPriceImpactBound(0.25e18);

        (uint256 sqrtMin, uint256 sqrtMax) = _boundsAtMark(100e18);

        assertEq(sqrtMin, _sqrt(75e18));
        assertEq(sqrtMax, _sqrt(125e18));
    }

    /* HELPERS */

    function _bounds(uint256 ammPrice, uint256 index, uint256 emaAmm, uint256 emaIndex)
        internal
        view
        returns (uint256 sqrtMin, uint256 sqrtMax)
    {
        return priceImpact.sqrtPriceBounds(_q96(ammPrice), _q96(index), _q96(emaAmm), _q96(emaIndex), _q96(100e18));
    }

    function _boundsAtMark(uint256 markPrice) internal view returns (uint256 sqrtMin, uint256 sqrtMax) {
        return priceImpact.sqrtPriceBounds(_q96(50e18), _q96(100e18), _q96(50e18), _q96(100e18), _q96(markPrice));
    }

    function _assertBand(uint256 sqrtMin, uint256 sqrtMax, uint256 expectedMin, uint256 expectedMax) internal pure {
        assertEq(sqrtMin, expectedMin, "lower bound should depend only on the mark");
        assertEq(sqrtMax, expectedMax, "upper bound should depend only on the mark");
    }

    function _q96(uint256 wadPrice) internal pure returns (uint256) {
        return wadPrice * Q96 / WAD;
    }

    function _sqrt(uint256 wadPrice) internal pure returns (uint256) {
        return _q96(wadPrice).mulSqrt(Q96);
    }
}
