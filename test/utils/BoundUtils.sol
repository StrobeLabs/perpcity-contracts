// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { StdUtils } from "forge-std/StdUtils.sol";

/// @dev Typed wrappers around forge-std's `bound` that narrow the result to the fuzzed parameter's type. Inputs widen
/// implicitly, so call sites pass narrow values without casts.
abstract contract BoundUtils is StdUtils {
    function boundUint24(uint256 x, uint256 min, uint256 max) internal pure returns (uint24) {
        return uint24(bound(x, min, max));
    }

    function boundUint128(uint256 x, uint256 min, uint256 max) internal pure returns (uint128) {
        return uint128(bound(x, min, max));
    }

    function boundUint160(uint256 x, uint256 min, uint256 max) internal pure returns (uint160) {
        return uint160(bound(x, min, max));
    }

    function boundInt24(int256 x, int256 min, int256 max) internal pure returns (int24) {
        return int24(bound(x, min, max));
    }

    function boundInt128(int256 x, int256 min, int256 max) internal pure returns (int128) {
        return int128(bound(x, min, max));
    }
}
