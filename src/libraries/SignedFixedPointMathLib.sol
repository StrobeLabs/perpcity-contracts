// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "solady/utils/SafeCastLib.sol";

/// @title SignedFixedPointMathLib
/// @notice Arithmetic library with signed operations for fixed-point numbers built on solady's FixedPointMathLib.
library SignedFixedPointMathLib {
    /// @notice Returns `a * b / denominator` using signed rounding semantics.
    /// @dev Computes the unsigned absolute result with FixedPointMathLib.fullMulDiv (which truncates the
    /// magnitude toward zero), then reapplies the sign. Rounding is therefore symmetric around zero, NOT
    /// floor/ceil:
    /// - `roundUp == false` rounds toward zero (e.g. -2.5 -> -2); for negative results this is NOT floor
    ///   (which would be -3), so it does not provide floor-style rounding toward negative infinity;
    /// - `roundUp == true` rounds toward positive infinity for both signs.
    /// Callers that require true floor rounding for negative results must adjust the result externally.
    /// Reverts if `denominator` is zero or if the absolute result cannot fit in int256.
    /// @param a The first signed integer.
    /// @param b The second signed integer.
    /// @param denominator The unsigned denominator.
    /// @param roundUp If true, rounds toward positive infinity; if false, rounds toward zero (NOT floor for
    /// negative results).
    /// @return result The signed multiplication/division result.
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

    /// @dev Returns `a * b > x * y` with 512-bit products.
    function fullMulGt(uint256 a, uint256 b, uint256 x, uint256 y) internal pure returns (bool) {
        return _fullMulCmp(a, b, x, y, false);
    }

    /// @dev Returns `a * b >= x * y` with 512-bit products.
    function fullMulGte(uint256 a, uint256 b, uint256 x, uint256 y) internal pure returns (bool) {
        return _fullMulCmp(a, b, x, y, true);
    }

    /// @dev Signed equity/value health-ratio compare. Zero value is treated as denominator 1.
    function healthRatioImproved(
        int256 equityAfter,
        uint256 valAfter,
        int256 equityBefore,
        uint256 valBefore,
        bool strict
    ) internal pure returns (bool) {
        if (equityBefore < 0 && equityAfter >= 0) return true;
        if (equityBefore >= 0 && equityAfter < 0) return false;

        uint256 afterDen = valAfter == 0 ? 1 : valAfter;
        uint256 beforeDen = valBefore == 0 ? 1 : valBefore;
        uint256 afterMag = FixedPointMathLib.abs(equityAfter);
        uint256 beforeMag = FixedPointMathLib.abs(equityBefore);

        return equityAfter >= 0
            ? _fullMulCmp(afterMag, beforeDen, beforeMag, afterDen, !strict)
            : _fullMulCmp(beforeMag, afterDen, afterMag, beforeDen, !strict);
    }

    function _fullMulCmp(uint256 a, uint256 b, uint256 x, uint256 y, bool orEqual) private pure returns (bool) {
        (uint256 aHi, uint256 aLo) = _mul512(a, b);
        (uint256 xHi, uint256 xLo) = _mul512(x, y);
        return aHi > xHi || (aHi == xHi && (orEqual ? aLo >= xLo : aLo > xLo));
    }

    function _mul512(uint256 a, uint256 b) private pure returns (uint256 hi, uint256 lo) {
        unchecked {
            lo = a * b;
            uint256 mm = mulmod(a, b, type(uint256).max);
            hi = mm - lo;
            if (mm < lo) hi -= 1;
        }
    }
}
