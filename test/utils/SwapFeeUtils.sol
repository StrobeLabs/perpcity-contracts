// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { E6, Q96 } from "src/libraries/Constants.sol";

/// @dev Swap-fee caps shared by the Foundry tests and the invariant harness, which cannot inherit `Defaults`.
abstract contract SwapFeeUtils {
    using FixedPointMathLib for *;

    // initial index of the default beacon ($50, scaled by 2^96)
    uint256 internal constant INITIAL_INDEX = 50 * Q96;
    uint256 internal constant MAX_DEFAULT_SWAP_INDEX = 55 * Q96;
    uint24 internal constant MAX_SWAP_FEE = 0.05e6;

    /// @dev Calculates the fee cap as |perpDelta| × INITIAL_INDEX / Q96 × MAX_SWAP_FEE / E6.
    function boundUSwapFee(int256 perpDelta) internal pure returns (uint256) {
        return boundUSwapFeeAtIndex(perpDelta, INITIAL_INDEX, MAX_SWAP_FEE);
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
