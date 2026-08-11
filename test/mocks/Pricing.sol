// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPricing} from "../../src/interfaces/modules/IPricing.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {WAD} from "../../src/libraries/Constants.sol";

/// @title Pricing
/// @notice Index-anchored, bounded-premium mark (curiousapple Proposal 7 / Mechanism A part 1).
/// @dev The mark is anchored to the Beacon `index` and only tracks the market's *smoothed* basis
///      (`emaAmm - emaIndex`), clamped to `±index·maxPremiumRatio`. The live AMM price is NOT an input to
///      the mark: it remains purely the execution price (swaps, slippage, price-impact, LP, capacity).
///      A same-block AMM move therefore never moves the mark, and the mark is guaranteed to satisfy
///      `index·(1 - maxPremiumRatio) <= mark <= index·(1 + maxPremiumRatio)` (nonzero for nonzero index).
///
///      `maxPremiumRatio` is a per-market parameter (`0 <= ratio < 1e18`). Production wires this as an
///      owner-settable value on `Perp`, passed into the stateless module per call so markets can share one
///      instance; for validation it is a constructor immutable here.
contract Pricing is IPricing {
    using FixedPointMathLib for *;

    /// @notice Maximum premium as a fraction of the index, scaled by 1e18 (e.g. 0.1e18 = 10%). `< 1e18`.
    uint256 public immutable maxPremiumRatio;

    constructor(uint256 maxPremiumRatio_) {
        require(maxPremiumRatio_ < WAD, "maxPremiumRatio too high");
        maxPremiumRatio = maxPremiumRatio_;
    }

    /// @inheritdoc IPricing
    /// @dev `mark = index + clamp(emaAmm - emaIndex, -maxPremium, +maxPremium)`, `maxPremium = index·ratio`.
    ///      `ammPrice` is intentionally ignored: the mark must not respond to the live/instantaneous AMM.
    function fairPrice(uint256, uint256 index, uint256 emaAmmPrice, uint256 emaIndex)
        external
        view
        returns (uint256)
    {
        uint256 maxPremium = index.mulWad(maxPremiumRatio);
        if (emaAmmPrice >= emaIndex) {
            uint256 premium = emaAmmPrice - emaIndex;
            if (premium > maxPremium) premium = maxPremium;
            return index + premium;
        } else {
            uint256 discount = emaIndex - emaAmmPrice;
            if (discount > maxPremium) discount = maxPremium;
            return index - discount; // >= index·(1 - ratio) >= 0 since ratio < 1e18
        }
    }
}
