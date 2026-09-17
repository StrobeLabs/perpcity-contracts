// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Ownable} from "@solady/src/auth/Ownable.sol";
import {Q96, WAD} from "../libraries/Constants.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";

/// @dev ABI used by the live v0.1.0 markets. Do not replace this with HEAD's
/// five-argument IPriceImpact signature until those markets are redeployed.

/// @title DirectionalPriceImpact
/// @notice Keeps adverse moves tightly bounded while allowing a bounded move
///         toward the index during convergence.
/// @dev The returned band never crosses the index. This lets a keeper move a
///      stale mark toward the index without granting the opposite direction
///      the same widened allowance. Both bounds are WAD-scaled price ratios.
contract DirectionalPriceImpact is Ownable {
    using FixedPointMathLib for uint256;

    uint256 public constant MAX_BOUND = WAD - 1;

    /// @notice Maximum movement away from the mark in either direction when
    ///         the mark and index are aligned.
    uint256 public adverseBound;

    /// @notice Maximum additional movement toward the index in one swap.
    uint256 public convergenceBound;

    event BoundsSet(uint256 adverseBound, uint256 convergenceBound);

    error BoundTooHigh();

    constructor(address owner, uint256 adverseBound_, uint256 convergenceBound_) {
        _initializeOwner(owner);
        _setBounds(adverseBound_, convergenceBound_);
    }

    /// @notice Updates the adverse and convergence bounds.
    /// @param adverseBound_ WAD-scaled movement away from the mark.
    /// @param convergenceBound_ WAD-scaled movement toward the index.
    function setBounds(uint256 adverseBound_, uint256 convergenceBound_) external onlyOwner {
        _setBounds(adverseBound_, convergenceBound_);
    }

    /// @notice Returns bounds for the deployed four-argument price-impact ABI.
    /// @dev The deployed markets anchor their mark to the AMM EMA, so the EMA
    ///      pair is the convergence reference here.
    function sqrtPriceBounds(uint256, uint256 index, uint256 emaAmmPrice, uint256)
        external
        view
        returns (uint256 sqrtMin, uint256 sqrtMax)
    {
        uint256 markPrice = emaAmmPrice;
        uint256 markDown = markPrice.mulWad(WAD - adverseBound);
        uint256 markUp = markPrice.mulWad(WAD + adverseBound);

        if (markPrice > index) {
            uint256 convergenceFloor = markPrice.mulWad(WAD - convergenceBound);
            sqrtMin = _sqrt(max(index, convergenceFloor));
            sqrtMax = _sqrt(markUp);
        } else if (markPrice < index) {
            uint256 convergenceCeiling = markPrice.mulWad(WAD + convergenceBound);
            sqrtMin = _sqrt(markDown);
            sqrtMax = _sqrt(min(index, convergenceCeiling));
        } else {
            sqrtMin = _sqrt(markDown);
            sqrtMax = _sqrt(markUp);
        }
    }

    function _setBounds(uint256 adverseBound_, uint256 convergenceBound_) internal {
        if (adverseBound_ > MAX_BOUND || convergenceBound_ > MAX_BOUND) revert BoundTooHigh();
        adverseBound = adverseBound_;
        convergenceBound = convergenceBound_;
        emit BoundsSet(adverseBound_, convergenceBound_);
    }

    function _sqrt(uint256 price) internal pure returns (uint256) {
        return price.mulSqrt(Q96);
    }

    function min(uint256 a, uint256 b) private pure returns (uint256) {
        return a < b ? a : b;
    }

    function max(uint256 a, uint256 b) private pure returns (uint256) {
        return a > b ? a : b;
    }
}
