// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";
import {PriceImpact} from "../../../src/modules/PriceImpact.sol";
import {IPriceImpact} from "../../../src/interfaces/modules/IPriceImpact.sol";
import {Q96, WAD} from "../../../src/libraries/Constants.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";

contract PriceImpactTest is Test {
    using FixedPointMathLib for uint256;

    address internal owner = makeAddr("owner");
    PriceImpact internal priceImpact;

    event PriceImpactBoundSet(uint256 priceImpactBound);

    function setUp() public {
        priceImpact = new PriceImpact(owner, 0.1e18);
    }

    function test_constructor_SetsOwnerAndBound() public view {
        assertEq(priceImpact.owner(), owner);
        assertEq(priceImpact.priceImpactBound(), 0.1e18);
    }

    function test_constructor_Reverts_PriceImpactBoundTooHigh() public {
        vm.expectRevert(IPriceImpact.PriceImpactBoundTooHigh.selector);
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
        vm.expectRevert(IPriceImpact.PriceImpactBoundTooHigh.selector);
        vm.prank(owner);
        priceImpact.setPriceImpactBound(WAD + 1);
    }

    function test_sqrtPriceBounds() public view {
        uint256 referencePrice = 100e18;

        (uint256 sqrtMin, uint256 sqrtMax) = priceImpact.sqrtPriceBounds(1, 2, referencePrice, 3);

        assertEq(sqrtMin, referencePrice.mulWad(0.9e18).mulSqrt(Q96));
        assertEq(sqrtMax, referencePrice.mulWad(1.1e18).mulSqrt(Q96));
    }

    function test_sqrtPriceBounds_ZeroBoundReturnsReferenceSqrtPrice() public {
        vm.prank(owner);
        priceImpact.setPriceImpactBound(0);

        uint256 referencePrice = 100e18;
        (uint256 sqrtMin, uint256 sqrtMax) = priceImpact.sqrtPriceBounds(0, 0, referencePrice, 0);

        uint256 sqrtReference = referencePrice.mulSqrt(Q96);
        assertEq(sqrtMin, sqrtReference);
        assertEq(sqrtMax, sqrtReference);
    }

    function test_sqrtPriceBounds_MaxBoundReturnsZeroMin() public {
        vm.prank(owner);
        priceImpact.setPriceImpactBound(WAD);

        (uint256 sqrtMin, uint256 sqrtMax) = priceImpact.sqrtPriceBounds(0, 0, 100e18, 0);

        assertEq(sqrtMin, 0);
        assertEq(sqrtMax, uint256(100e18).mulWad(2e18).mulSqrt(Q96));
    }
}
