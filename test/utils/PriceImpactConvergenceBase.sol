// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../Base.sol";

/// @dev Shared market setup for convergence scenarios and the exact price-boundary unit test.
abstract contract PriceImpactConvergenceBase is Base {
    /// @dev Keeps every trade in the ladder above well clear of the initial ratio, so the band is the only gate.
    uint128 internal constant DEEP_MARGIN = 500e6;

    // the deep maker (DEEP_MAKER_LIQUIDITY over maker 2's range) holds more margin here, so the band moves never
    // make it liquidatable
    uint128 internal constant DEEP_BOOK_MARGIN = 2000e6;

    function setUp() public override {
        super.setUp();
        openMaker1();
        openMaker2();
        openMaker(
            makerParams(users.maker2, DEEP_BOOK_MARGIN, MAKER_2_TICK_LOWER, MAKER_2_TICK_UPPER, DEEP_MAKER_LIQUIDITY)
        );
    }

    /// @dev Opens `perpDelta` with deep margin and no fee cap, as taker 1 when buying and taker 2 when selling.
    function _open(int256 perpDelta) internal returns (address holder, uint256 posId) {
        holder = perpDelta > 0 ? users.taker1 : users.taker2;
        posId = openTaker(takerParams(holder, DEEP_MARGIN, perpDelta, type(uint256).max));
    }
}
