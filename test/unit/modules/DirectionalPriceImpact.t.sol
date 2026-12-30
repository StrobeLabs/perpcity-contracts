// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {DirectionalPriceImpact} from "../../../src/modules/DirectionalPriceImpact.sol";
import {Q96, WAD} from "../../../src/libraries/Constants.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";

contract DirectionalPriceImpactTest is Test {
    using FixedPointMathLib for uint256;

    uint256 internal constant ADVERSE = 0.1e18;
    uint256 internal constant CONVERGENCE = 0.25e18;
    address internal owner = makeAddr("owner");
    DirectionalPriceImpact internal module;

    function setUp() public {
        module = new DirectionalPriceImpact(owner, ADVERSE, CONVERGENCE);
    }

    function test_markAboveIndexAllowsBoundedConvergenceWithoutWideningAdverseSide() public view {
        (uint256 sqrtMin, uint256 sqrtMax) = _bounds(100e18, 90e18);

        assertEq(sqrtMin, _sqrt(90e18), "convergence may reach the index");
        assertEq(sqrtMax, _sqrt(110e18), "adverse side stays at 10 percent");
    }

    function test_markAboveIndexCapsConvergenceWhenIndexIsTooFar() public view {
        (uint256 sqrtMin, uint256 sqrtMax) = _bounds(100e18, 50e18);

        assertEq(sqrtMin, _sqrt(75e18), "convergence side is capped");
        assertEq(sqrtMax, _sqrt(110e18));
    }

    function test_markBelowIndexIsSymmetric() public view {
        (uint256 sqrtMin, uint256 sqrtMax) = _bounds(100e18, 110e18);

        assertEq(sqrtMin, _sqrt(90e18), "adverse side stays at 10 percent");
        assertEq(sqrtMax, _sqrt(110e18), "convergence may reach the index");
    }

    function test_alignedMarkUsesAdverseBand() public view {
        (uint256 sqrtMin, uint256 sqrtMax) = _bounds(100e18, 100e18);

        assertEq(sqrtMin, _sqrt(90e18));
        assertEq(sqrtMax, _sqrt(110e18));
    }

    function test_rejectsHundredPercentBounds() public {
        vm.expectRevert(DirectionalPriceImpact.BoundTooHigh.selector);
        new DirectionalPriceImpact(owner, WAD, 0);

        vm.expectRevert(DirectionalPriceImpact.BoundTooHigh.selector);
        new DirectionalPriceImpact(owner, 0, WAD);
    }

    function test_selectorMatchesLiveV01Interface() public pure {
        assertEq(
            DirectionalPriceImpact.sqrtPriceBounds.selector,
            bytes4(keccak256("sqrtPriceBounds(uint256,uint256,uint256,uint256)"))
        );
        assertTrue(
            DirectionalPriceImpact.sqrtPriceBounds.selector
                != bytes4(keccak256("sqrtPriceBounds(uint256,uint256,uint256,uint256,uint256)"))
        );
    }

    function _bounds(uint256 mark, uint256 index) internal view returns (uint256, uint256) {
        return module.sqrtPriceBounds(_q96(1e18), _q96(index), _q96(mark), _q96(index));
    }

    function _q96(uint256 price) internal pure returns (uint256) {
        return price * Q96 / WAD;
    }

    function _sqrt(uint256 price) internal pure returns (uint256) {
        return _q96(price).mulSqrt(Q96);
    }
}
