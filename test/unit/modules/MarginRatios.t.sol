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
            users.owner,
            UPDATE_DELAY,
            MarginRatios.Ratios(1e6, 0.9e6, 0.8e6),
            MarginRatios.Ratios(0.1e6, 0.05e6, 0.02e6)
        );
    }

    // Reverts

    function test_constructor_Reverts_ZeroDelay() public {
        vm.expectRevert(MarginRatios.ZeroDelay.selector);
        new MarginRatios(
            users.owner, 0, MarginRatios.Ratios(1e6, 0.9e6, 0.8e6), MarginRatios.Ratios(0.1e6, 0.05e6, 0.02e6)
        );
    }

    function test_schedule_Reverts_UpdateAlreadyPending() public {
        vm.prank(users.owner);
        mr.scheduleMakerMarginRatios(MarginRatios.Ratios(0.95e6, 0.85e6, 0.75e6));
        vm.expectRevert(MarginRatios.UpdateAlreadyPending.selector);
        vm.prank(users.owner);
        mr.scheduleMakerMarginRatios(MarginRatios.Ratios(0.94e6, 0.84e6, 0.74e6));

        // the sides are independent: a taker schedule is still allowed
        vm.prank(users.owner);
        mr.scheduleTakerMarginRatios(MarginRatios.Ratios(0.2e6, 0.06e6, 0.03e6));
        vm.expectRevert(MarginRatios.UpdateAlreadyPending.selector);
        vm.prank(users.owner);
        mr.scheduleTakerMarginRatios(MarginRatios.Ratios(0.3e6, 0.07e6, 0.04e6));
    }

    function test_cancel_Reverts_NoPendingUpdate() public {
        vm.expectRevert(MarginRatios.NoPendingUpdate.selector);
        vm.prank(users.owner);
        mr.cancelMakerMarginRatios();
        vm.expectRevert(MarginRatios.NoPendingUpdate.selector);
        vm.prank(users.owner);
        mr.cancelTakerMarginRatios();
    }

    function test_execute_Reverts_NoPendingUpdate() public {
        vm.expectRevert(MarginRatios.NoPendingUpdate.selector);
        mr.executeMakerMarginRatios();
        vm.expectRevert(MarginRatios.NoPendingUpdate.selector);
        mr.executeTakerMarginRatios();
    }

    function test_execute_Reverts_UpdateNotReady() public {
        vm.prank(users.owner);
        mr.scheduleMakerMarginRatios(MarginRatios.Ratios(0.95e6, 0.85e6, 0.75e6));
        skip(UPDATE_DELAY - 1);
        vm.expectRevert(MarginRatios.UpdateNotReady.selector);
        mr.executeMakerMarginRatios();
    }

    function test_executeTakerMarginRatios_Reverts_UpdateNotReady() public {
        vm.prank(users.owner);
        mr.scheduleTakerMarginRatios(MarginRatios.Ratios(0.2e6, 0.06e6, 0.03e6));
        skip(UPDATE_DELAY - 1);
        vm.expectRevert(MarginRatios.UpdateNotReady.selector);
        mr.executeTakerMarginRatios();
    }

    function test_constructor_Reverts_InvalidMakerOrdering() public {
        for (uint256 i; i < 4; ++i) {
            MarginRatios.Ratios memory invalid = _invalidRatios(i);
            vm.expectRevert(MarginRatios.InvalidMarginRatios.selector);
            new MarginRatios(users.owner, UPDATE_DELAY, invalid, MarginRatios.Ratios(0.1e6, 0.05e6, 0.02e6));
        }
    }

    function test_scheduleMakerMarginRatios_Reverts_InvalidOrdering() public {
        for (uint256 i; i < 4; ++i) {
            vm.expectRevert(MarginRatios.InvalidMarginRatios.selector);
            vm.prank(users.owner);
            mr.scheduleMakerMarginRatios(_invalidRatios(i));
        }
    }

    function test_scheduleMakerMarginRatios_Reverts_Unauthorized() public {
        vm.expectRevert(Ownable.Unauthorized.selector);
        vm.prank(users.attacker);
        mr.scheduleMakerMarginRatios(MarginRatios.Ratios(3, 2, 1));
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

    function test_cancelMakerMarginRatios_Reverts_Unauthorized() public {
        vm.prank(users.owner);
        mr.scheduleMakerMarginRatios(MarginRatios.Ratios(3, 2, 1));
        vm.expectRevert(Ownable.Unauthorized.selector);
        vm.prank(users.attacker);
        mr.cancelMakerMarginRatios();
    }

    function test_constructor_Reverts_InvalidTakerOrdering() public {
        for (uint256 i; i < 4; ++i) {
            MarginRatios.Ratios memory invalid = _invalidRatios(i);
            vm.expectRevert(MarginRatios.InvalidMarginRatios.selector);
            new MarginRatios(users.owner, UPDATE_DELAY, MarginRatios.Ratios(1e6, 0.9e6, 0.8e6), invalid);
        }
    }

    function _invalidRatios(uint256 i) internal pure returns (MarginRatios.Ratios memory) {
        if (i == 0) return MarginRatios.Ratios(3, 3, 1);
        if (i == 1) return MarginRatios.Ratios(2, 3, 1);
        if (i == 2) return MarginRatios.Ratios(3, 1, 1);
        return MarginRatios.Ratios(3, 1, 2);
    }

    function test_scheduleTakerMarginRatios_Reverts_InvalidOrdering() public {
        for (uint256 i; i < 4; ++i) {
            vm.expectRevert(MarginRatios.InvalidMarginRatios.selector);
            vm.prank(users.owner);
            mr.scheduleTakerMarginRatios(_invalidRatios(i));
        }
    }

    function test_scheduleTakerMarginRatios_Reverts_Unauthorized() public {
        vm.expectRevert(Ownable.Unauthorized.selector);
        vm.prank(users.attacker);
        mr.scheduleTakerMarginRatios(MarginRatios.Ratios(3, 2, 1));
    }

    function test_cancelTakerMarginRatios_Reverts_Unauthorized() public {
        vm.prank(users.owner);
        mr.scheduleTakerMarginRatios(MarginRatios.Ratios(3, 2, 1));
        vm.expectRevert(Ownable.Unauthorized.selector);
        vm.prank(users.attacker);
        mr.cancelTakerMarginRatios();
    }

    // Rejection boundaries

    function test_cancelMarginRatios_clearsPendingWithoutActivating() public {
        uint48 executableAt = uint48(block.timestamp) + UPDATE_DELAY;
        vm.prank(users.owner);
        mr.scheduleMakerMarginRatios(MarginRatios.Ratios(0.9e6, 0.8e6, 0.7e6));

        vm.expectEmit(address(mr));
        emit MarginRatios.MakerMarginRatiosCancelled(MarginRatios.Ratios(0.9e6, 0.8e6, 0.7e6), executableAt);
        vm.prank(users.owner);
        mr.cancelMakerMarginRatios();

        _assertMakerRatios(MarginRatios.Ratios(1e6, 0.9e6, 0.8e6), "unchanged after cancel");
        (, uint48 pendingAt) = mr.pendingMakerRatios();
        assertEq(pendingAt, 0, "pending cleared after cancel");

        // a cancelled slot can be rescheduled, and a cancelled update can no longer execute
        vm.warp(executableAt);
        vm.expectRevert(MarginRatios.NoPendingUpdate.selector);
        mr.executeMakerMarginRatios();
        vm.prank(users.owner);
        mr.scheduleMakerMarginRatios(MarginRatios.Ratios(0.8e6, 0.7e6, 0.6e6));
    }

    // Happy paths

    function test_schedule_StoresPendingAndKeepsActive() public {
        vm.prank(users.owner);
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
        vm.prank(users.owner);
        mr.scheduleTakerMarginRatios(MarginRatios.Ratios(0.2e6, 0.06e6, 0.03e6));

        vm.expectEmit(address(mr));
        emit MarginRatios.TakerMarginRatiosCancelled(
            MarginRatios.Ratios(0.2e6, 0.06e6, 0.03e6), uint48(block.timestamp) + UPDATE_DELAY
        );
        vm.prank(users.owner);
        mr.cancelTakerMarginRatios();

        (MarginRatios.Ratios memory pending, uint48 executableAt) = mr.pendingTakerRatios();
        assertEq(abi.encode(pending), abi.encode(MarginRatios.Ratios(0, 0, 0)));
        assertEq(executableAt, 0, "pending update not cleared");
        (uint24 init, uint24 liq, uint24 backstop) = mr.takerMarginRatios();
        assertEq(init, 0.1e6);
        assertEq(liq, 0.05e6);
        assertEq(backstop, 0.02e6);

        // a cancelled slot can be rescheduled
        vm.prank(users.owner);
        mr.scheduleTakerMarginRatios(MarginRatios.Ratios(0.2e6, 0.06e6, 0.03e6));
    }

    function test_execute_ActivatesTupleAtomicallyAndClearsPending() public {
        vm.prank(users.owner);
        mr.scheduleMakerMarginRatios(MarginRatios.Ratios(0.95e6, 0.85e6, 0.75e6));
        skip(UPDATE_DELAY);

        vm.expectEmit(address(mr));
        emit MarginRatios.MakerMarginRatiosSet(MarginRatios.Ratios(0.95e6, 0.85e6, 0.75e6));
        vm.expectEmit(address(mr));
        emit MarginRatios.MakerMarginRatiosExecuted(
            MarginRatios.Ratios(0.95e6, 0.85e6, 0.75e6), uint48(block.timestamp)
        );
        mr.executeMakerMarginRatios();

        (uint24 init, uint24 liq, uint24 backstop) = mr.makerMarginRatios();
        assertEq(init, 0.95e6);
        assertEq(liq, 0.85e6);
        assertEq(backstop, 0.75e6);
        (MarginRatios.Ratios memory pending, uint48 executableAt) = mr.pendingMakerRatios();
        assertEq(abi.encode(pending), abi.encode(MarginRatios.Ratios(0, 0, 0)));
        assertEq(executableAt, 0, "pending update not cleared");

        // once executed, the slot is free for the next update
        vm.prank(users.owner);
        mr.scheduleMakerMarginRatios(MarginRatios.Ratios(0.96e6, 0.86e6, 0.76e6));
    }

    function test_execute_MaturedUpdateStaysExecutable() public {
        vm.prank(users.owner);
        mr.scheduleTakerMarginRatios(MarginRatios.Ratios(0.2e6, 0.06e6, 0.03e6));
        skip(UPDATE_DELAY + 365 days);

        vm.prank(users.attacker);
        mr.executeTakerMarginRatios();

        (uint24 init,,) = mr.takerMarginRatios();
        assertEq(init, 0.2e6);
    }

    function test_constructor_setsRatiosAndDelay() public view {
        _assertMakerRatios(MarginRatios.Ratios(1e6, 0.9e6, 0.8e6), "constructor");
        _assertTakerRatios(MarginRatios.Ratios(0.1e6, 0.05e6, 0.02e6), "constructor");
        assertEq(mr.UPDATE_DELAY(), UPDATE_DELAY);
    }

    function test_executeTakerMarginRatios_AtExactMaturity() public {
        MarginRatios.Ratios memory ratios = MarginRatios.Ratios(0.2e6, 0.06e6, 0.03e6);
        vm.prank(users.owner);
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
}
