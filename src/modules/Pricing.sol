// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Ownable} from "solady/src/auth/Ownable.sol";
import {FixedPointMathLib} from "solady/src/utils/FixedPointMathLib.sol";

import {IPricing} from "../interfaces/modules/IPricing.sol";
import {WAD} from "../libraries/Constants.sol";

/// @title Pricing
/// @notice Anchors the mark to the index with a bounded EMA price premium.
contract Pricing is IPricing, Ownable {
    using FixedPointMathLib for uint256;

    /// @notice Thrown when the configured maximum premium ratio is not strictly below 100%.
    error MaxPremiumRatioTooHigh();

    /// @notice Emitted when the maximum absolute mark premium relative to index is set.
    /// @param maxPremiumRatio The maximum absolute mark premium relative to index, scaled by 1e18.
    event MaxPremiumRatioSet(uint256 maxPremiumRatio);

    /// @notice Maximum premium the mark may carry over the index, WAD-scaled. Zero pins the mark to the index.
    uint256 public maxPremiumRatio;

    /*//////////////////////////////////////////////////////////////////////////
                                    CONSTRUCTOR
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Initializes Pricing configuration and ownership.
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
    /// positions that are already open. Emits {MaxPremiumRatioSet}.
    ///
    /// Requirements:
    /// - The caller must be the module owner; the premium fraction must be below 1e18.
    ///
    /// @param newMaxPremiumRatio WAD-scaled premium fraction, strictly below WAD.
    function setMaxPremiumRatio(uint256 newMaxPremiumRatio) external onlyOwner {
        _setMaxPremiumRatio(newMaxPremiumRatio);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                  MODULE INTERFACE
    //////////////////////////////////////////////////////////////////////////*/

    /// @inheritdoc IPricing
    /// @dev Returns `index + clamp(emaAmmPrice - emaIndex, -maxPremium, maxPremium)`, where `maxPremium` is `index
    /// * maxPremiumRatio / 1e18`. The live AMM input is ignored. Returns one for a zero result.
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

    /// @dev Requires a premium bound below 100%, stores it, and emits the update event.
    /// @param newMaxPremiumRatio The maximum absolute mark premium relative to index, scaled by 1e18.
    function _setMaxPremiumRatio(uint256 newMaxPremiumRatio) internal {
        require(newMaxPremiumRatio < WAD, MaxPremiumRatioTooHigh());
        maxPremiumRatio = newMaxPremiumRatio;
        emit MaxPremiumRatioSet(newMaxPremiumRatio);
    }
}
