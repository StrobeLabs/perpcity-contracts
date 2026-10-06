// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {PricePair} from "src/libraries/Structs.sol";
import {Q128, WAD} from "src/libraries/Constants.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";

/// @dev Test-side path evaluation with a shared high-precision decay and independently rounded convex weights.
library FundingReference {
    function decay(uint256 window, uint256 dt) internal pure returns (uint256) {
        return uint256(FixedPointMathLib.expWad(FixedPointMathLib.lnWad(int256(Q128)) - int256(dt * WAD / window)));
    }

    function checkpoint(PricePair memory start, PricePair memory spot, uint256 window, uint256 dt)
        internal
        pure
        returns (PricePair memory)
    {
        uint256 alpha = decay(window, dt);
        return PricePair(_ema(start.ammPrice, spot.ammPrice, alpha), _ema(start.index, spot.index, alpha));
    }

    function _ema(uint128 start, uint128 spot, uint256 alpha) private pure returns (uint128) {
        return uint128(
            FixedPointMathLib.fullMulDiv(start, alpha, Q128) + FixedPointMathLib.fullMulDiv(spot, Q128 - alpha, Q128)
        );
    }
}
