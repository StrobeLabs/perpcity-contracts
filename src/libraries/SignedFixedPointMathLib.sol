// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {FixedPointMathLib} from "solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "solady/src/utils/SafeCastLib.sol";

/// @title SignedFixedPointMathLib
/// @notice Arithmetic library with signed operations for fixed-point numbers built on solady's FixedPointMathLib.
library SignedFixedPointMathLib {
    /*//////////////////////////////////////////////////////////////////////////
                                      INTERNAL
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Returns `a * b > x * y` with 512-bit products.
    /// @param a The first operand.
    /// @param b The second operand.
    /// @param x The first operand of the comparison product.
    /// @param y The second operand of the comparison product.
    /// @return Whether `a * b` is strictly greater than `x * y`.
    function fullMulGt(uint256 a, uint256 b, uint256 x, uint256 y) internal pure returns (bool) {
        return _fullMulCmp(a, b, x, y, false);
    }

    /// @notice Calculates a signed full-precision product divided by an unsigned denominator.
    /// @dev Reverts for a zero denominator or a magnitude that cannot fit in int256. Negative results round toward
    /// zero in both modes; positive results round up only when requested.
    ///
    /// @param a The first signed factor.
    /// @param b The second signed factor.
    /// @param denominator The unsigned divisor.
    /// @param roundUp Whether to round toward positive infinity; false truncates toward zero.
    /// @return result The signed quotient.
    function sFullMulDiv(int256 a, int256 b, uint256 denominator, bool roundUp) internal pure returns (int256 result) {
        // Calculate on absolute values while tracking the sign of the final result.
        (uint256 unsignedA, uint256 unsignedB) = (FixedPointMathLib.abs(a), FixedPointMathLib.abs(b));
        bool negative = ((a < 0 && b > 0) || (a > 0 && b < 0)) ? true : false;

        // Convert the absolute result back to signed form before applying signed rounding.
        int256 absResult = SafeCastLib.toInt256(FixedPointMathLib.fullMulDiv(unsignedA, unsignedB, denominator));
        result = negative ? -absResult : absResult;

        // Rounding toward positive infinity increments only non-exact positive results.
        if (roundUp && !negative) {
            bool hasRemainder = mulmod(unsignedA, unsignedB, denominator) != 0;
            result += SafeCastLib.toInt256(hasRemainder ? 1 : 0);
        }
    }

    /*//////////////////////////////////////////////////////////////////////////
                                      PRIVATE
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Compares two unsigned 512-bit products, optionally accepting equality.
    /// @param a The first operand.
    /// @param b The second operand.
    /// @param x The first operand of the comparison product.
    /// @param y The second operand of the comparison product.
    /// @param orEqual Whether equal products also satisfy the comparison.
    /// @return Whether the product comparison holds.
    function _fullMulCmp(uint256 a, uint256 b, uint256 x, uint256 y, bool orEqual) private pure returns (bool) {
        (uint256 aHi, uint256 aLo) = _mul512(a, b);
        (uint256 xHi, uint256 xLo) = _mul512(x, y);
        return aHi > xHi || (aHi == xHi && (orEqual ? aLo >= xLo : aLo > xLo));
    }

    /// @dev Computes the high and low limbs of an unsigned 512-bit product.
    /// @param a The first operand.
    /// @param b The second operand.
    /// @return hi The most significant 256 bits of the product.
    /// @return lo The least significant 256 bits of the product.
    function _mul512(uint256 a, uint256 b) private pure returns (uint256 hi, uint256 lo) {
        // 512-bit multiplication: the low word wraps by construction and the high word is recovered from mulmod.
        unchecked {
            lo = a * b;
            uint256 mm = mulmod(a, b, type(uint256).max);
            hi = mm - lo;
            if (mm < lo) hi -= 1;
        }
    }
}
