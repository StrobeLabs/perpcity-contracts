// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Ownable} from "@solady/src/auth/Ownable.sol";
import {IPricing} from "../interfaces/modules/IPricing.sol";
import {WAD} from "../libraries/Constants.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";

/// @title Pricing
/// @notice Anchors the mark price to the index and adds the EMA amm premium, bounded to a fraction of the index:
///         fairPrice = index + clamp(emaAmmPrice - emaIndex, -index * maxPremiumRatio, +index * maxPremiumRatio).
/// @dev The live amm price is not an input. It stays the execution price for swaps, slippage, price impact, LP
///      accounting and capacity, but weighting it in the mark would let a single swap move PnL, margin health and
///      liquidation eligibility within the same transaction. The amm still reaches the mark through emaAmmPrice,
///      which only moves as time elapses, and the bound stops it from ratcheting the mark away from the index.
contract Pricing is IPricing, Ownable {
    using FixedPointMathLib for uint256;

    /// @notice Thrown when the configured maximum premium ratio is not strictly below 100%.
    error MaxPremiumRatioTooHigh();

    event MaxPremiumRatioSet(uint256 maxPremiumRatio);

    /// @notice Maximum premium the mark may carry over the index, WAD-scaled. Zero pins the mark to the index.
    uint256 public maxPremiumRatio;

    /*//////////////////////////////////////////////////////////////////////////
                                    CONSTRUCTOR
    //////////////////////////////////////////////////////////////////////////*/

    /// @param owner The initial owner allowed to update the maximum premium ratio.
    /// @param initialMaxPremiumRatio WAD-scaled premium fraction, strictly below WAD. Example: 0.1e18 is 10%.
    constructor(address owner, uint256 initialMaxPremiumRatio) {
        _initializeOwner(owner);
        _setMaxPremiumRatio(initialMaxPremiumRatio);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                       OWNER
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Sets the maximum premium the mark may carry over the index.
    /// @dev Applies from the next mark calculation, so it also reprices health and liquidation eligibility for
    ///      positions that are already open.
    /// @param newMaxPremiumRatio WAD-scaled premium fraction, strictly below WAD.
    function setMaxPremiumRatio(uint256 newMaxPremiumRatio) external onlyOwner {
        _setMaxPremiumRatio(newMaxPremiumRatio);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                  MODULE INTERFACE
    //////////////////////////////////////////////////////////////////////////*/

    /// @inheritdoc IPricing
    /// @dev maxPremiumRatio < WAD keeps maxPremium below a nonzero index, so the discount branch can neither
    ///      underflow nor return zero. Only a zero index reaches the floor of 1, which exists because the mark
    ///      must be nonzero and a reverting pricing module would freeze every market action.
    function fairPrice(uint256, uint256 index, uint256 emaAmmPrice, uint256 emaIndex)
        external
        view
        override
        returns (uint256)
    {
        uint256 maxPremium = index.mulWad(maxPremiumRatio);

        uint256 fair = emaAmmPrice >= emaIndex
            ? index + FixedPointMathLib.min(emaAmmPrice - emaIndex, maxPremium)
            : index - FixedPointMathLib.min(emaIndex - emaAmmPrice, maxPremium);

        return fair == 0 ? 1 : fair;
    }

    /*//////////////////////////////////////////////////////////////////////////
                                      INTERNAL
    //////////////////////////////////////////////////////////////////////////*/

    function _setMaxPremiumRatio(uint256 newMaxPremiumRatio) internal {
        require(newMaxPremiumRatio < WAD, MaxPremiumRatioTooHigh());
        maxPremiumRatio = newMaxPremiumRatio;
        emit MaxPremiumRatioSet(newMaxPremiumRatio);
    }
}
