// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {E6, Q96} from "../../src/libraries/Constants.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";

abstract contract SwapFeeUtils {
    using FixedPointMathLib for *;

    uint256 private constant DEFAULT_INDEX = 50 * Q96;
    uint256 internal constant MAX_DEFAULT_SWAP_INDEX = 55 * Q96;
    uint24 internal constant MAX_SWAP_FEE = 0.05e6;

    /// @dev Calculates the fee cap as |perpDelta| × DEFAULT_INDEX / Q96 × MAX_SWAP_FEE / E6.
    function boundUSwapFee(int256 perpDelta) internal pure returns (uint256) {
        return boundUSwapFeeAtIndex(perpDelta, DEFAULT_INDEX, MAX_SWAP_FEE);
    }

    /// @dev Calculates the fee cap as |perpDelta| × index / Q96 × MAX_SWAP_FEE / E6.
    function boundUSwapFeeAtIndex(int256 perpDelta, uint256 index) internal pure returns (uint256) {
        return boundUSwapFeeAtIndex(perpDelta, index, MAX_SWAP_FEE);
    }

    /// @dev Calculates the fee cap as |perpDelta| × index / Q96 × totalSwapFee / E6.
    function boundUSwapFeeAtIndex(int256 perpDelta, uint256 index, uint24 totalSwapFee)
        internal
        pure
        returns (uint256)
    {
        return perpDelta.abs().fullMulDiv(index, Q96).fullMulDiv(totalSwapFee, E6);
    }
}
