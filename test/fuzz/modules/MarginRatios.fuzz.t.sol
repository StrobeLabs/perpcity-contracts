// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {MarginRatios} from "../../../src/modules/MarginRatios.sol";

contract MarginRatiosFuzzTest is Test {
    MarginRatios internal mr;

    function setUp() public {
        mr = new MarginRatios();
    }

    function testFuzz_makerRatios_orderingAndBounds(uint8 _seed) public view {
        _seed;
        (uint24 init, uint24 liq, uint24 backstop) = mr.makerMarginRatios();
        assertGe(init, liq, "maker initial < liquidation");
        assertGe(liq, backstop, "maker liquidation < backstop");
        assertGt(backstop, 0, "maker backstop must be positive");
    }

    function testFuzz_takerRatios_orderingAndBounds(uint8 _seed) public view {
        _seed;
        (uint24 init, uint24 liq, uint24 backstop) = mr.takerMarginRatios();
        assertGe(init, liq, "taker initial < liquidation");
        assertGe(liq, backstop, "taker liquidation < backstop");
        assertGt(backstop, 0, "taker backstop must be positive");
    }

    function testFuzz_makerRatios_documentedValues(uint8 _seed) public view {
        _seed;
        (uint24 init, uint24 liq, uint24 backstop) = mr.makerMarginRatios();
        assertEq(init, 1e6);
        assertEq(liq, 0.9e6);
        assertEq(backstop, 0.8e6);
    }

    function testFuzz_takerRatios_documentedValues(uint8 _seed) public view {
        _seed;
        (uint24 init, uint24 liq, uint24 backstop) = mr.takerMarginRatios();
        assertEq(init, 0.1e6);
        assertEq(liq, 0.05e6);
        assertEq(backstop, 0.02e6);
    }

    function testFuzz_makerVsTaker_makerStricter(uint8 _seed) public view {
        _seed;
        (uint24 mInit, uint24 mLiq, uint24 mBackstop) = mr.makerMarginRatios();
        (uint24 tInit, uint24 tLiq, uint24 tBackstop) = mr.takerMarginRatios();
        assertGe(mInit, tInit, "maker initial should be at least taker initial");
        assertGe(mLiq, tLiq, "maker liq should be at least taker liq");
        assertGe(mBackstop, tBackstop, "maker backstop should be at least taker backstop");
    }
}
