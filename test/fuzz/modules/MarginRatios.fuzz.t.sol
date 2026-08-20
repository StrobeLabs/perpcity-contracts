// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {MarginRatios} from "../../mocks/MarginRatios.sol";
import {MarginRatios as MarginRatiosModule} from "../../../src/modules/MarginRatios.sol";
import {IMarginRatios} from "../../../src/interfaces/modules/IMarginRatios.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";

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

contract MarginRatiosModuleFuzzTest is Test {
    MarginRatiosModule internal mr;

    function setUp() public {
        mr = new MarginRatiosModule(address(this), 1e6, 0.9e6, 0.8e6, 0.1e6, 0.05e6, 0.02e6);
    }

    /// @dev Sorts three fuzzed values into a strictly ordered init > liq > backstop triple.
    function _ordered(uint24 a, uint24 b, uint24 c) internal pure returns (uint24 init, uint24 liq, uint24 backstop) {
        (init, liq, backstop) = (a, b, c);
        if (init < liq) (init, liq) = (liq, init);
        if (liq < backstop) (liq, backstop) = (backstop, liq);
        if (init < liq) (init, liq) = (liq, init);
        vm.assume(init > liq && liq > backstop);
    }

    function test_constructor_setsRatios() public view {
        (uint24 mInit, uint24 mLiq, uint24 mBackstop) = mr.makerMarginRatios();
        assertEq(mInit, 1e6);
        assertEq(mLiq, 0.9e6);
        assertEq(mBackstop, 0.8e6);

        (uint24 tInit, uint24 tLiq, uint24 tBackstop) = mr.takerMarginRatios();
        assertEq(tInit, 0.1e6);
        assertEq(tLiq, 0.05e6);
        assertEq(tBackstop, 0.02e6);
    }

    function testFuzz_setMakerMarginRatios_acceptsOrdered(uint24 a, uint24 b, uint24 c) public {
        (uint24 init, uint24 liq, uint24 backstop) = _ordered(a, b, c);

        vm.expectEmit(address(mr));
        emit IMarginRatios.MakerMarginRatiosSet(init, liq, backstop);
        mr.setMakerMarginRatios(init, liq, backstop);

        (uint24 newInit, uint24 newLiq, uint24 newBackstop) = mr.makerMarginRatios();
        assertEq(newInit, init, "maker init not updated");
        assertEq(newLiq, liq, "maker liq not updated");
        assertEq(newBackstop, backstop, "maker backstop not updated");
    }

    function testFuzz_setTakerMarginRatios_acceptsOrdered(uint24 a, uint24 b, uint24 c) public {
        (uint24 init, uint24 liq, uint24 backstop) = _ordered(a, b, c);

        vm.expectEmit(address(mr));
        emit IMarginRatios.TakerMarginRatiosSet(init, liq, backstop);
        mr.setTakerMarginRatios(init, liq, backstop);

        (uint24 newInit, uint24 newLiq, uint24 newBackstop) = mr.takerMarginRatios();
        assertEq(newInit, init, "taker init not updated");
        assertEq(newLiq, liq, "taker liq not updated");
        assertEq(newBackstop, backstop, "taker backstop not updated");
    }

    function testFuzz_setMarginRatios_revertsWhenUnordered(uint24 init, uint24 liq, uint24 backstop) public {
        vm.assume(init <= liq || liq <= backstop);

        vm.expectRevert(IMarginRatios.InvalidMarginRatios.selector);
        mr.setMakerMarginRatios(init, liq, backstop);

        vm.expectRevert(IMarginRatios.InvalidMarginRatios.selector);
        mr.setTakerMarginRatios(init, liq, backstop);
    }

    function testFuzz_constructor_revertsWhenUnordered(uint24 init, uint24 liq, uint24 backstop) public {
        vm.assume(init <= liq || liq <= backstop);

        vm.expectRevert(IMarginRatios.InvalidMarginRatios.selector);
        new MarginRatiosModule(address(this), init, liq, backstop, 0.1e6, 0.05e6, 0.02e6);

        vm.expectRevert(IMarginRatios.InvalidMarginRatios.selector);
        new MarginRatiosModule(address(this), 1e6, 0.9e6, 0.8e6, init, liq, backstop);
    }

    function testFuzz_setMarginRatios_revertsUnauthorized(address caller) public {
        vm.assume(caller != address(this));

        vm.prank(caller);
        vm.expectRevert(Ownable.Unauthorized.selector);
        mr.setMakerMarginRatios(1e6, 0.9e6, 0.8e6);

        vm.prank(caller);
        vm.expectRevert(Ownable.Unauthorized.selector);
        mr.setTakerMarginRatios(0.1e6, 0.05e6, 0.02e6);
    }
}
