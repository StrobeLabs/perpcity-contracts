// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Defaults} from "../../utils/Defaults.sol";
import {MarginRatios as MarginRatiosModule} from "src/modules/MarginRatios.sol";
import {Ownable} from "solady/src/auth/Ownable.sol";

contract MarginRatiosModuleFuzzTest is Defaults {
    MarginRatiosModule internal mr;

    function setUp() public {
        createUsers();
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
        vm.prank(users.attacker);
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
        vm.prank(users.attacker);
        mr.executeTakerMarginRatios();

        _assertTakerRatios(ratios, "active after execute");
        (, uint48 pendingAt) = mr.pendingTakerRatios();
        assertEq(pendingAt, 0, "pending cleared after execute");
    }

    function testFuzz_scheduleMarginRatios_Reverts_WhenUnordered(uint24 init, uint24 liq, uint24 backstop) public {
        vm.assume(init <= liq || liq <= backstop);
        MarginRatiosModule.Ratios memory unordered = MarginRatiosModule.Ratios(init, liq, backstop);

        vm.expectRevert(MarginRatiosModule.InvalidMarginRatios.selector);
        mr.scheduleMakerMarginRatios(unordered);

        vm.expectRevert(MarginRatiosModule.InvalidMarginRatios.selector);
        mr.scheduleTakerMarginRatios(unordered);
    }

    function testFuzz_constructor_Reverts_WhenUnordered(uint24 init, uint24 liq, uint24 backstop) public {
        vm.assume(init <= liq || liq <= backstop);
        MarginRatiosModule.Ratios memory unordered = MarginRatiosModule.Ratios(init, liq, backstop);

        vm.expectRevert(MarginRatiosModule.InvalidMarginRatios.selector);
        new MarginRatiosModule(address(this), UPDATE_DELAY, unordered, MarginRatiosModule.Ratios(0.1e6, 0.05e6, 0.02e6));

        vm.expectRevert(MarginRatiosModule.InvalidMarginRatios.selector);
        new MarginRatiosModule(address(this), UPDATE_DELAY, MarginRatiosModule.Ratios(1e6, 0.9e6, 0.8e6), unordered);
    }

    function testFuzz_scheduleAndCancel_Reverts_Unauthorized(address caller) public {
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
}
