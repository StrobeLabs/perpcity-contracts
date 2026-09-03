// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {MarginRatios} from "../../mocks/MarginRatios.sol";
import {MarginRatios as MarginRatiosModule} from "../../../src/modules/MarginRatios.sol";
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
    uint48 internal constant UPDATE_DELAY = 2 days;

    MarginRatiosModule internal mr;

    function setUp() public {
        mr = new MarginRatiosModule(
            address(this),
            UPDATE_DELAY,
            MarginRatiosModule.Ratios(1e6, 0.9e6, 0.8e6),
            MarginRatiosModule.Ratios(0.1e6, 0.05e6, 0.02e6)
        );
    }

    /// @dev Sorts three fuzzed values into a strictly ordered init > liq > backstop tuple.
    function _ordered(uint24 a, uint24 b, uint24 c) internal pure returns (MarginRatiosModule.Ratios memory) {
        if (a < b) (a, b) = (b, a);
        if (b < c) (b, c) = (c, b);
        if (a < b) (a, b) = (b, a);
        vm.assume(a > b && b > c);
        return MarginRatiosModule.Ratios(a, b, c);
    }

    function _assertMakerRatios(MarginRatiosModule.Ratios memory expected, string memory label) internal view {
        (uint24 init, uint24 liq, uint24 backstop) = mr.makerMarginRatios();
        assertEq(init, expected.init, string.concat("maker init: ", label));
        assertEq(liq, expected.liq, string.concat("maker liq: ", label));
        assertEq(backstop, expected.backstop, string.concat("maker backstop: ", label));
    }

    function _assertTakerRatios(MarginRatiosModule.Ratios memory expected, string memory label) internal view {
        (uint24 init, uint24 liq, uint24 backstop) = mr.takerMarginRatios();
        assertEq(init, expected.init, string.concat("taker init: ", label));
        assertEq(liq, expected.liq, string.concat("taker liq: ", label));
        assertEq(backstop, expected.backstop, string.concat("taker backstop: ", label));
    }

    function test_constructor_setsRatiosAndDelay() public view {
        _assertMakerRatios(MarginRatiosModule.Ratios(1e6, 0.9e6, 0.8e6), "constructor");
        _assertTakerRatios(MarginRatiosModule.Ratios(0.1e6, 0.05e6, 0.02e6), "constructor");
        assertEq(mr.UPDATE_DELAY(), UPDATE_DELAY);
    }

    function test_constructor_Reverts_ZeroDelay() public {
        vm.expectRevert(MarginRatiosModule.ZeroDelay.selector);
        new MarginRatiosModule(
            address(this),
            0,
            MarginRatiosModule.Ratios(1e6, 0.9e6, 0.8e6),
            MarginRatiosModule.Ratios(0.1e6, 0.05e6, 0.02e6)
        );
    }

    function testFuzz_scheduleMakerMarginRatios_activatesAfterDelay(uint24 a, uint24 b, uint24 c) public {
        MarginRatiosModule.Ratios memory ratios = _ordered(a, b, c);
        uint48 executableAt = uint48(block.timestamp) + UPDATE_DELAY;

        vm.expectEmit(address(mr));
        emit MarginRatiosModule.MakerMarginRatiosScheduled(ratios, executableAt);
        mr.scheduleMakerMarginRatios(ratios);

        // the active tuple stays unchanged during the delay, and executing early reverts
        _assertMakerRatios(MarginRatiosModule.Ratios(1e6, 0.9e6, 0.8e6), "unchanged while pending");
        vm.warp(executableAt - 1);
        vm.expectRevert(MarginRatiosModule.UpdateNotReady.selector);
        mr.executeMakerMarginRatios();

        // a matured update activates the complete tuple atomically, executable by anyone
        vm.warp(executableAt);
        vm.expectEmit(address(mr));
        emit MarginRatiosModule.MakerMarginRatiosSet(ratios);
        vm.expectEmit(address(mr));
        emit MarginRatiosModule.MakerMarginRatiosExecuted(ratios, executableAt);
        vm.prank(makeAddr("anyone"));
        mr.executeMakerMarginRatios();

        _assertMakerRatios(ratios, "active after execute");
        (, uint48 pendingAt) = mr.pendingMakerRatios();
        assertEq(pendingAt, 0, "pending cleared after execute");
    }

    function testFuzz_scheduleTakerMarginRatios_activatesAfterDelay(uint24 a, uint24 b, uint24 c) public {
        MarginRatiosModule.Ratios memory ratios = _ordered(a, b, c);
        uint48 executableAt = uint48(block.timestamp) + UPDATE_DELAY;

        vm.expectEmit(address(mr));
        emit MarginRatiosModule.TakerMarginRatiosScheduled(ratios, executableAt);
        mr.scheduleTakerMarginRatios(ratios);

        _assertTakerRatios(MarginRatiosModule.Ratios(0.1e6, 0.05e6, 0.02e6), "unchanged while pending");
        vm.warp(executableAt - 1);
        vm.expectRevert(MarginRatiosModule.UpdateNotReady.selector);
        mr.executeTakerMarginRatios();

        vm.warp(executableAt);
        vm.expectEmit(address(mr));
        emit MarginRatiosModule.TakerMarginRatiosSet(ratios);
        vm.expectEmit(address(mr));
        emit MarginRatiosModule.TakerMarginRatiosExecuted(ratios, executableAt);
        vm.prank(makeAddr("anyone"));
        mr.executeTakerMarginRatios();

        _assertTakerRatios(ratios, "active after execute");
        (, uint48 pendingAt) = mr.pendingTakerRatios();
        assertEq(pendingAt, 0, "pending cleared after execute");
    }

    function testFuzz_scheduleMarginRatios_revertsWhenUnordered(uint24 init, uint24 liq, uint24 backstop) public {
        vm.assume(init <= liq || liq <= backstop);
        MarginRatiosModule.Ratios memory unordered = MarginRatiosModule.Ratios(init, liq, backstop);

        vm.expectRevert(MarginRatiosModule.InvalidMarginRatios.selector);
        mr.scheduleMakerMarginRatios(unordered);

        vm.expectRevert(MarginRatiosModule.InvalidMarginRatios.selector);
        mr.scheduleTakerMarginRatios(unordered);
    }

    function testFuzz_constructor_revertsWhenUnordered(uint24 init, uint24 liq, uint24 backstop) public {
        vm.assume(init <= liq || liq <= backstop);
        MarginRatiosModule.Ratios memory unordered = MarginRatiosModule.Ratios(init, liq, backstop);

        vm.expectRevert(MarginRatiosModule.InvalidMarginRatios.selector);
        new MarginRatiosModule(address(this), UPDATE_DELAY, unordered, MarginRatiosModule.Ratios(0.1e6, 0.05e6, 0.02e6));

        vm.expectRevert(MarginRatiosModule.InvalidMarginRatios.selector);
        new MarginRatiosModule(address(this), UPDATE_DELAY, MarginRatiosModule.Ratios(1e6, 0.9e6, 0.8e6), unordered);
    }

    function testFuzz_scheduleAndCancel_revertUnauthorized(address caller) public {
        vm.assume(caller != address(this));

        vm.prank(caller);
        vm.expectRevert(Ownable.Unauthorized.selector);
        mr.scheduleMakerMarginRatios(MarginRatiosModule.Ratios(1e6, 0.9e6, 0.8e6));

        vm.prank(caller);
        vm.expectRevert(Ownable.Unauthorized.selector);
        mr.scheduleTakerMarginRatios(MarginRatiosModule.Ratios(0.1e6, 0.05e6, 0.02e6));

        mr.scheduleMakerMarginRatios(MarginRatiosModule.Ratios(0.9e6, 0.8e6, 0.7e6));
        vm.prank(caller);
        vm.expectRevert(Ownable.Unauthorized.selector);
        mr.cancelMakerMarginRatios();
    }

    function test_scheduleMarginRatios_Reverts_UpdateAlreadyPending() public {
        mr.scheduleMakerMarginRatios(MarginRatiosModule.Ratios(0.9e6, 0.8e6, 0.7e6));
        vm.expectRevert(MarginRatiosModule.UpdateAlreadyPending.selector);
        mr.scheduleMakerMarginRatios(MarginRatiosModule.Ratios(0.8e6, 0.7e6, 0.6e6));

        // the taker side is independent
        mr.scheduleTakerMarginRatios(MarginRatiosModule.Ratios(0.2e6, 0.1e6, 0.05e6));
        vm.expectRevert(MarginRatiosModule.UpdateAlreadyPending.selector);
        mr.scheduleTakerMarginRatios(MarginRatiosModule.Ratios(0.3e6, 0.2e6, 0.1e6));
    }

    function test_cancelMarginRatios_clearsPendingWithoutActivating() public {
        uint48 executableAt = uint48(block.timestamp) + UPDATE_DELAY;
        mr.scheduleMakerMarginRatios(MarginRatiosModule.Ratios(0.9e6, 0.8e6, 0.7e6));

        vm.expectEmit(address(mr));
        emit MarginRatiosModule.MakerMarginRatiosCancelled(MarginRatiosModule.Ratios(0.9e6, 0.8e6, 0.7e6), executableAt);
        mr.cancelMakerMarginRatios();

        _assertMakerRatios(MarginRatiosModule.Ratios(1e6, 0.9e6, 0.8e6), "unchanged after cancel");
        (, uint48 pendingAt) = mr.pendingMakerRatios();
        assertEq(pendingAt, 0, "pending cleared after cancel");

        // a cancelled slot can be rescheduled, and a cancelled update can no longer execute
        vm.warp(executableAt);
        vm.expectRevert(MarginRatiosModule.NoPendingUpdate.selector);
        mr.executeMakerMarginRatios();
        mr.scheduleMakerMarginRatios(MarginRatiosModule.Ratios(0.8e6, 0.7e6, 0.6e6));
    }

    function test_executeAndCancel_Revert_NoPendingUpdate() public {
        vm.expectRevert(MarginRatiosModule.NoPendingUpdate.selector);
        mr.executeMakerMarginRatios();
        vm.expectRevert(MarginRatiosModule.NoPendingUpdate.selector);
        mr.executeTakerMarginRatios();
        vm.expectRevert(MarginRatiosModule.NoPendingUpdate.selector);
        mr.cancelMakerMarginRatios();
        vm.expectRevert(MarginRatiosModule.NoPendingUpdate.selector);
        mr.cancelTakerMarginRatios();
    }
}
