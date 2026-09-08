// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {MarginRatios} from "../../../src/modules/MarginRatios.sol";

contract MarginRatiosTest is Test {
    uint48 internal constant UPDATE_DELAY = 2 days;

    MarginRatios internal mr;

    function setUp() public {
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

    function test_schedule_Reverts_UpdateAlreadyPending() public {
        mr.scheduleMakerMarginRatios(MarginRatios.Ratios(0.95e6, 0.85e6, 0.75e6));
        vm.expectRevert(MarginRatios.UpdateAlreadyPending.selector);
        mr.scheduleMakerMarginRatios(MarginRatios.Ratios(0.94e6, 0.84e6, 0.74e6));

        // the sides are independent: a taker schedule is still allowed
        mr.scheduleTakerMarginRatios(MarginRatios.Ratios(0.2e6, 0.06e6, 0.03e6));
        vm.expectRevert(MarginRatios.UpdateAlreadyPending.selector);
        mr.scheduleTakerMarginRatios(MarginRatios.Ratios(0.3e6, 0.07e6, 0.04e6));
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

        vm.prank(makeAddr("randomExecutor"));
        mr.executeTakerMarginRatios();

        (uint24 init,,) = mr.takerMarginRatios();
        assertEq(init, 0.2e6);
    }
}
