// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Defaults} from "../../utils/Defaults.sol";
import {Ownable} from "solady/src/auth/Ownable.sol";
import {MarginRatios} from "src/modules/MarginRatios.sol";

contract MarginRatiosTest is Defaults {
    MarginRatios internal mr;

    function setUp() public {
        createUsers();
        mr = new MarginRatios(
            address(this),
            UPDATE_DELAY,
            MarginRatios.Ratios(1e6, 0.9e6, 0.8e6),
            MarginRatios.Ratios(0.1e6, 0.05e6, 0.02e6)
        );
    }

    function test_constructor_Reverts_ZeroDelay() public {
        vm.expectRevert(MarginRatios.ZeroDelay.selector);
        new MarginRatios(
            address(this), 0, MarginRatios.Ratios(1e6, 0.9e6, 0.8e6), MarginRatios.Ratios(0.1e6, 0.05e6, 0.02e6)
        );
    }

    function test_schedule_Reverts_UpdateAlreadyPending() public {
        mr.scheduleMakerMarginRatios(MarginRatios.Ratios(0.95e6, 0.85e6, 0.75e6));
        vm.expectRevert(MarginRatios.UpdateAlreadyPending.selector);
        mr.scheduleMakerMarginRatios(MarginRatios.Ratios(0.94e6, 0.84e6, 0.74e6));

        // the sides are independent: a taker schedule is still allowed
        mr.scheduleTakerMarginRatios(MarginRatios.Ratios(0.2e6, 0.06e6, 0.03e6));
        vm.expectRevert(MarginRatios.UpdateAlreadyPending.selector);
        mr.scheduleTakerMarginRatios(MarginRatios.Ratios(0.3e6, 0.07e6, 0.04e6));
    }

    function test_cancel_Reverts_NoPendingUpdate() public {
        vm.expectRevert(MarginRatios.NoPendingUpdate.selector);
        mr.cancelMakerMarginRatios();
        vm.expectRevert(MarginRatios.NoPendingUpdate.selector);
        mr.cancelTakerMarginRatios();
    }

    function test_execute_Reverts_NoPendingUpdate() public {
        vm.expectRevert(MarginRatios.NoPendingUpdate.selector);
        mr.executeMakerMarginRatios();
        vm.expectRevert(MarginRatios.NoPendingUpdate.selector);
        mr.executeTakerMarginRatios();
    }

    function test_execute_Reverts_UpdateNotReady() public {
        mr.scheduleMakerMarginRatios(MarginRatios.Ratios(0.95e6, 0.85e6, 0.75e6));
        skip(UPDATE_DELAY - 1);
        vm.expectRevert(MarginRatios.UpdateNotReady.selector);
        mr.executeMakerMarginRatios();
    }

    function test_schedule_StoresPendingAndKeepsActive() public {
        mr.scheduleMakerMarginRatios(MarginRatios.Ratios(0.95e6, 0.85e6, 0.75e6));

        (MarginRatios.Ratios memory pending, uint48 executableAt) = mr.pendingMakerRatios();
        assertEq(pending.init, 0.95e6);
        assertEq(pending.liq, 0.85e6);
        assertEq(pending.backstop, 0.75e6);
        assertEq(executableAt, uint48(block.timestamp) + UPDATE_DELAY);

        (uint24 init, uint24 liq, uint24 backstop) = mr.makerMarginRatios();
        assertEq(init, 1e6, "active init changed by scheduling");
        assertEq(liq, 0.9e6, "active liq changed by scheduling");
        assertEq(backstop, 0.8e6, "active backstop changed by scheduling");
    }

    function test_cancel_ClearsPendingAndKeepsActive() public {
        mr.scheduleTakerMarginRatios(MarginRatios.Ratios(0.2e6, 0.06e6, 0.03e6));

        vm.expectEmit(address(mr));
        emit MarginRatios.TakerMarginRatiosCancelled(
            MarginRatios.Ratios(0.2e6, 0.06e6, 0.03e6), uint48(block.timestamp) + UPDATE_DELAY
        );
        mr.cancelTakerMarginRatios();

        (, uint48 executableAt) = mr.pendingTakerRatios();
        assertEq(executableAt, 0, "pending update not cleared");
        (uint24 init,,) = mr.takerMarginRatios();
        assertEq(init, 0.1e6, "active tuple changed by cancel");

        // a cancelled slot can be rescheduled
        mr.scheduleTakerMarginRatios(MarginRatios.Ratios(0.2e6, 0.06e6, 0.03e6));
    }

    function test_execute_ActivatesTupleAtomicallyAndClearsPending() public {
        mr.scheduleMakerMarginRatios(MarginRatios.Ratios(0.95e6, 0.85e6, 0.75e6));
        skip(UPDATE_DELAY);

        vm.expectEmit(address(mr));
        emit MarginRatios.MakerMarginRatiosSet(MarginRatios.Ratios(0.95e6, 0.85e6, 0.75e6));
        mr.executeMakerMarginRatios();

        (uint24 init, uint24 liq, uint24 backstop) = mr.makerMarginRatios();
        assertEq(init, 0.95e6);
        assertEq(liq, 0.85e6);
        assertEq(backstop, 0.75e6);
        (, uint48 executableAt) = mr.pendingMakerRatios();
        assertEq(executableAt, 0, "pending update not cleared");

        // once executed, the slot is free for the next update
        mr.scheduleMakerMarginRatios(MarginRatios.Ratios(0.96e6, 0.86e6, 0.76e6));
    }

    function test_execute_MaturedUpdateStaysExecutable() public {
        mr.scheduleTakerMarginRatios(MarginRatios.Ratios(0.2e6, 0.06e6, 0.03e6));
        skip(UPDATE_DELAY + 365 days);

        vm.prank(users.attacker);
        mr.executeTakerMarginRatios();

        (uint24 init,,) = mr.takerMarginRatios();
        assertEq(init, 0.2e6);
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

    function test_constructor_setsRatiosAndDelay() public view {
        _assertMakerRatios(MarginRatios.Ratios(1e6, 0.9e6, 0.8e6), "constructor");
        _assertTakerRatios(MarginRatios.Ratios(0.1e6, 0.05e6, 0.02e6), "constructor");
        assertEq(mr.UPDATE_DELAY(), UPDATE_DELAY);
    }

    function test_cancelMarginRatios_clearsPendingWithoutActivating() public {
        uint48 executableAt = uint48(block.timestamp) + UPDATE_DELAY;
        mr.scheduleMakerMarginRatios(MarginRatios.Ratios(0.9e6, 0.8e6, 0.7e6));

        vm.expectEmit(address(mr));
        emit MarginRatios.MakerMarginRatiosCancelled(MarginRatios.Ratios(0.9e6, 0.8e6, 0.7e6), executableAt);
        mr.cancelMakerMarginRatios();

        _assertMakerRatios(MarginRatios.Ratios(1e6, 0.9e6, 0.8e6), "unchanged after cancel");
        (, uint48 pendingAt) = mr.pendingMakerRatios();
        assertEq(pendingAt, 0, "pending cleared after cancel");

        // a cancelled slot can be rescheduled, and a cancelled update can no longer execute
        vm.warp(executableAt);
        vm.expectRevert(MarginRatios.NoPendingUpdate.selector);
        mr.executeMakerMarginRatios();
        mr.scheduleMakerMarginRatios(MarginRatios.Ratios(0.8e6, 0.7e6, 0.6e6));
    }

    function _invalidRatios(uint256 i) internal pure returns (MarginRatios.Ratios memory) {
        if (i == 0) return MarginRatios.Ratios(3, 3, 1);
        if (i == 1) return MarginRatios.Ratios(2, 3, 1);
        if (i == 2) return MarginRatios.Ratios(3, 1, 1);
        return MarginRatios.Ratios(3, 1, 2);
    }

    function _ratiosState() internal view returns (bytes32) {
        (uint24 mi, uint24 ml, uint24 mb) = mr.makerMarginRatios();
        (uint24 ti, uint24 tl, uint24 tb) = mr.takerMarginRatios();
        (MarginRatios.Ratios memory pm, uint48 ma) = mr.pendingMakerRatios();
        (MarginRatios.Ratios memory pt, uint48 ta) = mr.pendingTakerRatios();
        return keccak256(abi.encode(mi, ml, mb, ti, tl, tb, pm, ma, pt, ta));
    }

    function test_executeTakerMarginRatios_Reverts_UpdateNotReady() public {
        mr.scheduleTakerMarginRatios(MarginRatios.Ratios(0.2e6, 0.06e6, 0.03e6));
        skip(UPDATE_DELAY - 1);
        vm.expectRevert(MarginRatios.UpdateNotReady.selector);
        mr.executeTakerMarginRatios();
    }

    function test_executeTakerMarginRatios_AtExactMaturity() public {
        MarginRatios.Ratios memory ratios = MarginRatios.Ratios(0.2e6, 0.06e6, 0.03e6);
        mr.scheduleTakerMarginRatios(ratios);
        skip(UPDATE_DELAY);
        vm.expectEmit(address(mr));
        emit MarginRatios.TakerMarginRatiosSet(ratios);
        vm.expectEmit(address(mr));
        emit MarginRatios.TakerMarginRatiosExecuted(ratios, uint48(block.timestamp));
        vm.prank(users.attacker);
        mr.executeTakerMarginRatios();
        _assertTakerRatios(ratios, "exact maturity");
        (MarginRatios.Ratios memory pending, uint48 pendingAt) = mr.pendingTakerRatios();
        assertEq(keccak256(abi.encode(pending)), keccak256(abi.encode(MarginRatios.Ratios(0, 0, 0))));
        assertEq(pendingAt, 0);
    }

    function test_constructor_Reverts_InvalidMakerOrdering() public {
        for (uint256 i; i < 4; ++i) {
            MarginRatios.Ratios memory invalid = _invalidRatios(i);
            vm.expectRevert(MarginRatios.InvalidMarginRatios.selector);
            new MarginRatios(address(this), UPDATE_DELAY, invalid, MarginRatios.Ratios(0.1e6, 0.05e6, 0.02e6));
        }
    }

    function test_scheduleMakerMarginRatios_Reverts_InvalidOrdering() public {
        bytes32 beforeState = _ratiosState();
        for (uint256 i; i < 4; ++i) {
            vm.expectRevert(MarginRatios.InvalidMarginRatios.selector);
            mr.scheduleMakerMarginRatios(_invalidRatios(i));
            assertEq(_ratiosState(), beforeState);
        }
    }

    function test_scheduleMakerMarginRatios_Reverts_Unauthorized() public {
        bytes32 beforeState = _ratiosState();
        vm.expectRevert(Ownable.Unauthorized.selector);
        vm.prank(users.attacker);
        mr.scheduleMakerMarginRatios(MarginRatios.Ratios(3, 2, 1));
        assertEq(_ratiosState(), beforeState);
    }

    function test_cancelMakerMarginRatios_Reverts_Unauthorized() public {
        mr.scheduleMakerMarginRatios(MarginRatios.Ratios(3, 2, 1));
        bytes32 beforeState = _ratiosState();
        vm.expectRevert(Ownable.Unauthorized.selector);
        vm.prank(users.attacker);
        mr.cancelMakerMarginRatios();
        assertEq(_ratiosState(), beforeState);
    }

    function test_constructor_Reverts_InvalidTakerOrdering() public {
        for (uint256 i; i < 4; ++i) {
            MarginRatios.Ratios memory invalid = _invalidRatios(i);
            vm.expectRevert(MarginRatios.InvalidMarginRatios.selector);
            new MarginRatios(address(this), UPDATE_DELAY, MarginRatios.Ratios(1e6, 0.9e6, 0.8e6), invalid);
        }
    }

    function test_scheduleTakerMarginRatios_Reverts_InvalidOrdering() public {
        bytes32 beforeState = _ratiosState();
        for (uint256 i; i < 4; ++i) {
            vm.expectRevert(MarginRatios.InvalidMarginRatios.selector);
            mr.scheduleTakerMarginRatios(_invalidRatios(i));
            assertEq(_ratiosState(), beforeState);
        }
    }

    function test_scheduleTakerMarginRatios_Reverts_Unauthorized() public {
        bytes32 beforeState = _ratiosState();
        vm.expectRevert(Ownable.Unauthorized.selector);
        vm.prank(users.attacker);
        mr.scheduleTakerMarginRatios(MarginRatios.Ratios(3, 2, 1));
        assertEq(_ratiosState(), beforeState);
    }

    function test_cancelTakerMarginRatios_Reverts_Unauthorized() public {
        mr.scheduleTakerMarginRatios(MarginRatios.Ratios(3, 2, 1));
        bytes32 beforeState = _ratiosState();
        vm.expectRevert(Ownable.Unauthorized.selector);
        vm.prank(users.attacker);
        mr.cancelTakerMarginRatios();
        assertEq(_ratiosState(), beforeState);
    }
}
