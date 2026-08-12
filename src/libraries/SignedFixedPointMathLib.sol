// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "solady/utils/SafeCastLib.sol";

/// @title SignedFixedPointMathLib
/// @notice Arithmetic library with signed operations for fixed-point numbers built on solady's FixedPointMathLib.
library SignedFixedPointMathLib {
    /// @notice Returns `a * b / denominator` using signed rounding semantics.
    /// @dev Computes the unsigned absolute result with FixedPointMathLib.fullMulDiv, then reapplies the sign.
    /// Reverts if `denominator` is zero or if the absolute result cannot fit in int256.
    /// @param a The first signed integer.
    /// @param b The second signed integer.
    /// @param denominator The unsigned denominator.
    /// @param roundUp If true, rounds toward positive infinity; otherwise rounds toward zero.
    /// @return result The signed multiplication/division result.
    function sFullMulDiv(int256 a, int256 b, uint256 denominator, bool roundUp) internal pure returns (int256 result) {
        // Calculate on absolute values while tracking the sign of the final result.
        (uint256 unsignedA, uint256 unsignedB) = (FixedPointMathLib.abs(a), FixedPointMathLib.abs(b));
        bool negative = ((a < 0 && b > 0) || (a > 0 && b < 0)) ? true : false;

        uint256 unsignedResult = FixedPointMathLib.fullMulDiv(unsignedA, unsignedB, denominator);

        // rd3-I-20: a negative result whose magnitude is exactly 2**255 is representable as type(int256).min,
        // but 2**255 is not a positive int256, so the checked cast below would revert. Return it directly.
        if (negative && unsignedResult == uint256(type(int256).min)) {
            return type(int256).min;
        }

        // Convert the absolute result back to signed form before applying signed rounding.
        int256 absResult = SafeCastLib.toInt256(unsignedResult);
        result = negative ? -absResult : absResult;

        // Rounding toward positive infinity increments only non-exact positive results.
        if (roundUp && !negative) {
            bool hasRemainder = mulmod(unsignedA, unsignedB, denominator) != 0;
            result += SafeCastLib.toInt256(hasRemainder ? 1 : 0);
        }
    }
}
