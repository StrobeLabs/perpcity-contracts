// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { Test } from "forge-std/Test.sol";
import { MAX_SWAP_SQRT_PRICE, MAX_TICK, MIN_SWAP_SQRT_PRICE, MIN_TICK } from "src/libraries/Constants.sol";

contract TerminalTickConstantsTest is Test {
    function test_swapLimitConstants_MatchTickMath() public pure {
        assertEq(MAX_SWAP_SQRT_PRICE, TickMath.getSqrtPriceAtTick(MAX_TICK) - 1);
        assertEq(MIN_SWAP_SQRT_PRICE, TickMath.getSqrtPriceAtTick(MIN_TICK));
    }
}
