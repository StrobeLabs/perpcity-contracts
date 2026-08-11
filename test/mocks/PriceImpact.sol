// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPriceImpact} from "../../src/interfaces/modules/IPriceImpact.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {Q96, WAD} from "../../src/libraries/Constants.sol";

/// @title PriceImpact
/// @notice A basic implementation of a price impact module.
/// @dev The allowed band is anchored to the Beacon `index` (not the AMM's own moving average) so the AMM cannot be
/// ratcheted arbitrarily far from the oracle. The half-width of the band, `deviation`, is a constructor immutable.
contract PriceImpact is IPriceImpact {
    using FixedPointMathLib for *;

    /// @notice Half-width of the allowed band as a fraction of the index, scaled by 1e18 (e.g. 0.1e18 = 10%).
    uint256 public immutable deviation;

    constructor(uint256 deviation_) {
        deviation = deviation_;
    }

    /// @dev Bounds are ±`deviation` around the current index price.
    function sqrtPriceBounds(uint256, uint256 index, uint256, uint256)
        external
        view
        returns (uint256 sqrtMin, uint256 sqrtMax)
    {
        sqrtMin = index.mulWad(WAD - deviation).mulSqrt(Q96);
        sqrtMax = index.mulWad(WAD + deviation).mulSqrt(Q96);
    }
}
