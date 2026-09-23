// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Ownable} from "@solady/src/auth/Ownable.sol";
import {IPriceImpact} from "../interfaces/modules/IPriceImpact.sol";
import {Q96, WAD} from "../libraries/Constants.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";

/// @title PriceImpact
/// @notice Bounds AMM movement symmetrically around the mark price: [mark * (1 - bound), mark * (1 + bound)].
/// @dev See IPriceImpact for why the band is anchored to the mark, how PerpAmmLogic relaxes it toward the mark, and
///      how this bound composes with the pricing module's premium bound.
/// @dev The relaxation carries a cost specific to this band: an index jump that relocates the band past the AMM lets
///      a single trade carry the AMM the whole way to the new mark, which can make a wave of positions liquidatable
///      at once.
contract PriceImpact is IPriceImpact, Ownable {
    using FixedPointMathLib for uint256;

    /// @notice The symmetric price impact bound, WAD-scaled. Zero pins the AMM to the mark.
    uint256 public priceImpactBound;

    event PriceImpactBoundSet(uint256 priceImpactBound);

    /// @notice Thrown when the configured price impact bound is not strictly below 100%.
    error PriceImpactBoundTooHigh();

    /*//////////////////////////////////////////////////////////////////////////
                                    CONSTRUCTOR
    //////////////////////////////////////////////////////////////////////////*/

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
    /// @dev Applies from the next swap. Tightening below the current AMM/mark divergence does not strand the market,
    ///      because the convergence relaxation still admits swaps toward the mark.
    /// @param newPriceImpactBound The new bound, WAD-scaled, strictly below WAD.
    function setPriceImpactBound(uint256 newPriceImpactBound) external onlyOwner {
        _setPriceImpactBound(newPriceImpactBound);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                  MODULE INTERFACE
    //////////////////////////////////////////////////////////////////////////*/

    /// @inheritdoc IPriceImpact
    /// @dev A bound below WAD keeps the floor positive for a nonzero mark, so no swap can reach zero. The mark is
    ///      fixed within a block unless the beacon reports a new index, so the band cannot move mid-transaction.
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

    function _setPriceImpactBound(uint256 newPriceImpactBound) internal {
        require(newPriceImpactBound < WAD, PriceImpactBoundTooHigh());
        priceImpactBound = newPriceImpactBound;
        emit PriceImpactBoundSet(newPriceImpactBound);
    }
}
