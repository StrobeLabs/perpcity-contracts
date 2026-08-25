// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Ownable} from "@solady/src/auth/Ownable.sol";
import {IPriceImpact} from "../interfaces/modules/IPriceImpact.sol";
import {Q96, WAD} from "../libraries/Constants.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";

/// @title PriceImpact
/// @notice Bounds AMM movement symmetrically around the AMM EMA reference price.
contract PriceImpact is IPriceImpact, Ownable {
    using FixedPointMathLib for uint256;

    /// @notice Maximum accepted price impact bound, equal to 100%.
    uint256 public constant MAX_PRICE_IMPACT_BOUND = WAD;

    /// @notice The symmetric price impact bound, WAD-scaled.
    uint256 public priceImpactBound;

    event PriceImpactBoundSet(uint256 priceImpactBound);

    error PriceImpactBoundTooHigh();

    constructor(address owner, uint256 initialPriceImpactBound) {
        _initializeOwner(owner);
        _setPriceImpactBound(initialPriceImpactBound);
    }

    /// @notice Updates the symmetric price impact bound.
    /// @param newPriceImpactBound The new bound, WAD-scaled.
    function setPriceImpactBound(uint256 newPriceImpactBound) external onlyOwner {
        _setPriceImpactBound(newPriceImpactBound);
    }

    /// @inheritdoc IPriceImpact
    function sqrtPriceBounds(uint256, uint256, uint256 emaAmmPrice, uint256)
        external
        view
        override
        returns (uint256 sqrtMin, uint256 sqrtMax)
    {
        uint256 bound = priceImpactBound;

        sqrtMin = emaAmmPrice.mulWad(WAD - bound).mulSqrt(Q96);
        sqrtMax = emaAmmPrice.mulWad(WAD + bound).mulSqrt(Q96);
    }

    function _setPriceImpactBound(uint256 newPriceImpactBound) internal {
        require(newPriceImpactBound <= MAX_PRICE_IMPACT_BOUND, PriceImpactBoundTooHigh());
        priceImpactBound = newPriceImpactBound;
        emit PriceImpactBoundSet(newPriceImpactBound);
    }
}
