// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "solady/utils/SafeCastLib.sol";

/// @title SignedFixedPointMathLib
/// @notice Arithmetic library with signed operations for fixed-point numbers built on solady's FixedPointMathLib.
library SignedFixedPointMathLib {
    /// @notice Returns `floor(x * y / d)` where `x` and `y` are signed integers and `d` is an unsigned integer
    /// @dev This function uses FixedPointMathLib.fullMulDiv. This function reverts if `d` is zero.
    /// @param a The first signed integer
    /// @param b The second signed integer
    /// @param denominator The unsigned denominator
    /// @param roundUp Whether to round towards positive infinity
    /// @return result The result of the multiplication and division
    function sFullMulDiv(int256 a, int256 b, uint256 denominator, bool roundUp) internal pure returns (int256 result) {
        // convert the signed integers to unsigned while keeping track of the resulting sign after multiplication
        (uint256 unsignedA, uint256 unsignedB) = (FixedPointMathLib.abs(a), FixedPointMathLib.abs(b));
        bool negative = ((a < 0 && b > 0) || (a > 0 && b < 0)) ? true : false;

        // use fullMulDiv to calculate absolute value of result, then convert back to a signed integer
        int256 absResult = SafeCastLib.toInt256(FixedPointMathLib.fullMulDiv(unsignedA, unsignedB, denominator));
        result = negative ? -absResult : absResult;

        if (roundUp && !negative) {
            bool hasRemainder = mulmod(unsignedA, unsignedB, denominator) != 0;
            result += SafeCastLib.toInt256(hasRemainder ? 1 : 0);
        }
    }
}
