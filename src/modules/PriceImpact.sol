// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Ownable} from "solady/src/auth/Ownable.sol";
import {FixedPointMathLib} from "solady/src/utils/FixedPointMathLib.sol";

import {IPriceImpact} from "../interfaces/modules/IPriceImpact.sol";
import {Q96, WAD} from "../libraries/Constants.sol";

/// @title PriceImpact
/// @notice Bounds swap prices symmetrically around the mark.
contract PriceImpact is IPriceImpact, Ownable {
    using FixedPointMathLib for uint256;

    /// @notice The symmetric price impact bound, WAD-scaled. Zero pins the AMM to the mark.
    uint256 public priceImpactBound;

    /// @notice Emitted when the relative swap-price bound around mark is set.
    /// @param priceImpactBound The relative price bound around mark, scaled by 1e18.
    event PriceImpactBoundSet(uint256 priceImpactBound);

    /// @notice Thrown when the configured price impact bound is not strictly below 100%.
    error PriceImpactBoundTooHigh();

    /*//////////////////////////////////////////////////////////////////////////
                                    CONSTRUCTOR
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Initializes PriceImpact configuration and ownership.
    /// @param owner The initial owner allowed to update the price impact bound.
    /// @param initialPriceImpactBound WAD-scaled bound, strictly below WAD. Example: 0.1e18 is 10%.
    constructor(address owner, uint256 initialPriceImpactBound) {
        _initializeOwner(owner);
        _setPriceImpactBound(initialPriceImpactBound);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                       OWNER
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Updates the symmetric price impact bound.
    /// @dev Applies from the next swap. Tightening below the current AMM/mark divergence does not strand the
    /// market, because the convergence relaxation still admits swaps toward the mark. Emits {PriceImpactBoundSet}.
    ///
    /// Requirements:
    /// - The caller must be the module owner; the relative bound must be below 1e18.
    ///
    /// @param newPriceImpactBound The new bound, WAD-scaled, strictly below WAD.
    function setPriceImpactBound(uint256 newPriceImpactBound) external onlyOwner {
        _setPriceImpactBound(newPriceImpactBound);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                  MODULE INTERFACE
    //////////////////////////////////////////////////////////////////////////*/

    /// @inheritdoc IPriceImpact
    /// @dev Uses `markPrice * (1 - bound)` and `markPrice * (1 + bound)` before converting to square root prices. A
    /// bound below 1e18 keeps the lower price positive for a nonzero mark.
    function sqrtPriceBounds(uint256, uint256, uint256, uint256, uint256 markPrice)
        external
        view
        override
        returns (uint256 sqrtMin, uint256 sqrtMax)
    {
        sqrtMin = markPrice.mulWad(WAD - priceImpactBound).mulSqrt(Q96);
        sqrtMax = markPrice.mulWad(WAD + priceImpactBound).mulSqrt(Q96);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                      INTERNAL
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Requires a bound below 100%, stores it, and emits the update event.
    /// @param newPriceImpactBound The maximum relative deviation from mark, scaled by 1e18.
    function _setPriceImpactBound(uint256 newPriceImpactBound) internal {
        require(newPriceImpactBound < WAD, PriceImpactBoundTooHigh());
        priceImpactBound = newPriceImpactBound;
        emit PriceImpactBoundSet(newPriceImpactBound);
    }
}
