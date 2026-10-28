// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { MarginRatios } from "src/modules/MarginRatios.sol";

import { Defaults } from "../../utils/Defaults.sol";

contract MarginRatiosFuzzTest is Defaults {
    MarginRatios internal mr;

    function setUp() public {
        createUsers();
        mr = new MarginRatios(users.owner, TIMELOCK_DELAY, defaultMakerRatios(), defaultTakerRatios());
    }

    // Reverts

    function testFuzz_scheduleMarginRatios_Reverts_InvalidMarginRatios(
        uint24 init,
        uint24 liq,
        uint24 backstop
    )
        public
    {
        MarginRatios.Ratios memory unordered = _unordered(init, liq, backstop);

        vm.expectRevert(MarginRatios.InvalidMarginRatios.selector);
        vm.prank(users.owner);
        mr.scheduleMakerMarginRatios(unordered);

        vm.expectRevert(MarginRatios.InvalidMarginRatios.selector);
        vm.prank(users.owner);
        mr.scheduleTakerMarginRatios(unordered);
    }

    function testFuzz_constructor_Reverts_InvalidMarginRatios(uint24 init, uint24 liq, uint24 backstop) public {
        MarginRatios.Ratios memory unordered = _unordered(init, liq, backstop);

        vm.expectRevert(MarginRatios.InvalidMarginRatios.selector);
        new MarginRatios(users.owner, TIMELOCK_DELAY, unordered, defaultTakerRatios());

        vm.expectRevert(MarginRatios.InvalidMarginRatios.selector);
        new MarginRatios(users.owner, TIMELOCK_DELAY, defaultMakerRatios(), unordered);
    }

    // Happy paths

    function testFuzz_scheduleMakerMarginRatios_ActivatesAfterDelay(uint24 init, uint24 liq, uint24 backstop) public {
        MarginRatios.Ratios memory ratios = _ordered(init, liq, backstop);
        uint48 executableAt = uint48(block.timestamp) + TIMELOCK_DELAY;

        vm.expectEmit(address(mr));
        emit MarginRatios.MakerMarginRatiosScheduled(ratios, executableAt);
        vm.prank(users.owner);
        mr.scheduleMakerMarginRatios(ratios);

        // the active tuple stays unchanged during the delay, and executing early reverts
        _assertMakerRatios(defaultMakerRatios(), "unchanged while pending");
        vm.warp(executableAt - 1);
        vm.expectRevert(MarginRatios.UpdateNotReady.selector);
        vm.prank(users.attacker);
        mr.executeMakerMarginRatios();

        // a matured update activates the complete tuple atomically, executable by anyone
        vm.warp(executableAt);
        vm.expectEmit(address(mr));
        emit MarginRatios.MakerMarginRatiosSet(ratios);
        vm.expectEmit(address(mr));
        emit MarginRatios.MakerMarginRatiosExecuted(ratios, executableAt);
        vm.prank(users.attacker);
        mr.executeMakerMarginRatios();

        _assertMakerRatios(ratios, "active after execute");
        (MarginRatios.Ratios memory pending, uint48 pendingAt) = mr.pendingMakerRatios();
        assertEq(abi.encode(pending), abi.encode(MarginRatios.Ratios(0, 0, 0)));
        assertEq(pendingAt, 0, "pending cleared after execute");
    }

    function testFuzz_scheduleTakerMarginRatios_ActivatesAfterDelay(uint24 init, uint24 liq, uint24 backstop) public {
        MarginRatios.Ratios memory ratios = _ordered(init, liq, backstop);
        uint48 executableAt = uint48(block.timestamp) + TIMELOCK_DELAY;

        vm.expectEmit(address(mr));
        emit MarginRatios.TakerMarginRatiosScheduled(ratios, executableAt);
        vm.prank(users.owner);
        mr.scheduleTakerMarginRatios(ratios);

        _assertTakerRatios(defaultTakerRatios(), "unchanged while pending");
        vm.warp(executableAt - 1);
        vm.expectRevert(MarginRatios.UpdateNotReady.selector);
        vm.prank(users.attacker);
        mr.executeTakerMarginRatios();

        vm.warp(executableAt);
        vm.expectEmit(address(mr));
        emit MarginRatios.TakerMarginRatiosSet(ratios);
        vm.expectEmit(address(mr));
        emit MarginRatios.TakerMarginRatiosExecuted(ratios, executableAt);
        vm.prank(users.attacker);
        mr.executeTakerMarginRatios();

        _assertTakerRatios(ratios, "active after execute");
        (MarginRatios.Ratios memory pending, uint48 pendingAt) = mr.pendingTakerRatios();
        assertEq(abi.encode(pending), abi.encode(MarginRatios.Ratios(0, 0, 0)));
        assertEq(pendingAt, 0, "pending cleared after execute");
    }

    // Helpers

    /// @dev Bounds three fuzzed values into a strictly ordered init > liq > backstop tuple.
    function _ordered(uint24 init, uint24 liq, uint24 backstop) internal pure returns (MarginRatios.Ratios memory) {
        backstop = uint24(bound(backstop, 0, type(uint24).max - 2));
        liq = uint24(bound(liq, uint256(backstop) + 1, type(uint24).max - 1));
        init = uint24(bound(init, uint256(liq) + 1, type(uint24).max));
        return MarginRatios.Ratios(init, liq, backstop);
    }

    /// @dev Keeps a tuple with init <= liq as it is, and otherwise bounds backstop to at least liq, so the result
    /// always breaks init > liq > backstop.
    function _unordered(uint24 init, uint24 liq, uint24 backstop) internal pure returns (MarginRatios.Ratios memory) {
        if (init > liq) backstop = uint24(bound(backstop, liq, type(uint24).max));
        return MarginRatios.Ratios(init, liq, backstop);
    }

    function _assertMakerRatios(MarginRatios.Ratios memory expected, string memory label) internal view {
        (uint24 init, uint24 liq, uint24 backstop) = mr.makerMarginRatios();
        assertEq(init, expected.init, string.concat("maker init: ", label));
        assertEq(liq, expected.liq, string.concat("maker liq: ", label));
        assertEq(backstop, expected.backstop, string.concat("maker backstop: ", label));
    }

    function _assertTakerRatios(MarginRatios.Ratios memory expected, string memory label) internal view {
        (uint24 init, uint24 liq, uint24 backstop) = mr.takerMarginRatios();
        assertEq(init, expected.init, string.concat("taker init: ", label));
        assertEq(liq, expected.liq, string.concat("taker liq: ", label));
        assertEq(backstop, expected.backstop, string.concat("taker backstop: ", label));
    }
}
