// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { Ownable } from "solady/src/auth/Ownable.sol";
import { IPerp } from "src/interfaces/IPerp.sol";
import { E6 } from "src/libraries/Constants.sol";
import { PositionPreview } from "src/libraries/Structs.sol";
import { MarginRatios } from "src/modules/MarginRatios.sol";
import { Base } from "./../../Base.sol";
import { Assertions } from "./../../utils/Assertions.sol";
import { Defaults } from "./../../utils/Defaults.sol";

contract MarginRatiosTest is Defaults, Assertions {
    MarginRatios internal mr;

    function setUp() public {
        createUsers();
        mr = new MarginRatios(users.owner, TIMELOCK_DELAY, defaultMakerRatios(), defaultTakerRatios());
    }

    // Reverts

    function test_constructor_Reverts_ZeroDelay() public {
        vm.expectRevert(MarginRatios.ZeroDelay.selector);
        new MarginRatios(users.owner, 0, defaultMakerRatios(), defaultTakerRatios());
    }

    function test_constructor_Reverts_InvalidMakerMarginRatios() public {
        for (uint256 i; i < 4; ++i) {
            MarginRatios.Ratios memory invalid = _invalidRatios(i);
            vm.expectRevert(MarginRatios.InvalidMarginRatios.selector);
            new MarginRatios(users.owner, TIMELOCK_DELAY, invalid, defaultTakerRatios());
        }
    }

    function test_constructor_Reverts_InvalidTakerMarginRatios() public {
        for (uint256 i; i < 4; ++i) {
            MarginRatios.Ratios memory invalid = _invalidRatios(i);
            vm.expectRevert(MarginRatios.InvalidMarginRatios.selector);
            new MarginRatios(users.owner, TIMELOCK_DELAY, defaultMakerRatios(), invalid);
        }
    }

    function test_scheduleMakerMarginRatios_Reverts_InvalidMarginRatios() public {
        for (uint256 i; i < 4; ++i) {
            vm.expectRevert(MarginRatios.InvalidMarginRatios.selector);
            vm.prank(users.owner);
            mr.scheduleMakerMarginRatios(_invalidRatios(i));
        }
    }

    function test_scheduleTakerMarginRatios_Reverts_InvalidMarginRatios() public {
        for (uint256 i; i < 4; ++i) {
            vm.expectRevert(MarginRatios.InvalidMarginRatios.selector);
            vm.prank(users.owner);
            mr.scheduleTakerMarginRatios(_invalidRatios(i));
        }
    }

    function test_scheduleMakerMarginRatios_Reverts_Unauthorized() public {
        vm.expectRevert(Ownable.Unauthorized.selector);
        vm.prank(users.attacker);
        mr.scheduleMakerMarginRatios(_newMakerRatios());
    }

    function test_scheduleTakerMarginRatios_Reverts_Unauthorized() public {
        vm.expectRevert(Ownable.Unauthorized.selector);
        vm.prank(users.attacker);
        mr.scheduleTakerMarginRatios(_newTakerRatios());
    }

    function test_scheduleMarginRatios_Reverts_UpdateAlreadyPending() public {
        vm.prank(users.owner);
        mr.scheduleMakerMarginRatios(_newMakerRatios());
        vm.expectRevert(MarginRatios.UpdateAlreadyPending.selector);
        vm.prank(users.owner);
        mr.scheduleMakerMarginRatios(defaultMakerRatios());

        // the sides are independent: a taker schedule is still allowed
        vm.prank(users.owner);
        mr.scheduleTakerMarginRatios(_newTakerRatios());
        vm.expectRevert(MarginRatios.UpdateAlreadyPending.selector);
        vm.prank(users.owner);
        mr.scheduleTakerMarginRatios(defaultTakerRatios());
    }

    function test_cancelMakerMarginRatios_Reverts_Unauthorized() public {
        vm.prank(users.owner);
        mr.scheduleMakerMarginRatios(_newMakerRatios());
        vm.expectRevert(Ownable.Unauthorized.selector);
        vm.prank(users.attacker);
        mr.cancelMakerMarginRatios();
    }

    function test_cancelTakerMarginRatios_Reverts_Unauthorized() public {
        vm.prank(users.owner);
        mr.scheduleTakerMarginRatios(_newTakerRatios());
        vm.expectRevert(Ownable.Unauthorized.selector);
        vm.prank(users.attacker);
        mr.cancelTakerMarginRatios();
    }

    function test_cancelMarginRatios_Reverts_NoPendingUpdate() public {
        vm.expectRevert(MarginRatios.NoPendingUpdate.selector);
        vm.prank(users.owner);
        mr.cancelMakerMarginRatios();
        vm.expectRevert(MarginRatios.NoPendingUpdate.selector);
        vm.prank(users.owner);
        mr.cancelTakerMarginRatios();
    }

    function test_executeMarginRatios_Reverts_NoPendingUpdate() public {
        vm.expectRevert(MarginRatios.NoPendingUpdate.selector);
        vm.prank(users.owner);
        mr.executeMakerMarginRatios();
        vm.expectRevert(MarginRatios.NoPendingUpdate.selector);
        vm.prank(users.owner);
        mr.executeTakerMarginRatios();
    }

    function test_executeMakerMarginRatios_Reverts_UpdateNotReady() public {
        vm.prank(users.owner);
        mr.scheduleMakerMarginRatios(_newMakerRatios());
        skip(TIMELOCK_DELAY - 1);
        vm.expectRevert(MarginRatios.UpdateNotReady.selector);
        vm.prank(users.owner);
        mr.executeMakerMarginRatios();
    }

    function test_executeTakerMarginRatios_Reverts_UpdateNotReady() public {
        vm.prank(users.owner);
        mr.scheduleTakerMarginRatios(_newTakerRatios());
        skip(TIMELOCK_DELAY - 1);
        vm.expectRevert(MarginRatios.UpdateNotReady.selector);
        vm.prank(users.owner);
        mr.executeTakerMarginRatios();
    }

    // Happy paths

    function test_constructor_SetsRatiosAndDelay() public view {
        assertMakerMarginRatios(mr, defaultMakerRatios(), "constructor");
        assertTakerMarginRatios(mr, defaultTakerRatios(), "constructor");
        assertEq(mr.UPDATE_DELAY(), TIMELOCK_DELAY);
    }

    function test_scheduleMakerMarginRatios_StoresPendingAndKeepsActive() public {
        vm.prank(users.owner);
        mr.scheduleMakerMarginRatios(_newMakerRatios());

        (MarginRatios.Ratios memory pending, uint48 executableAt) = mr.pendingMakerRatios();
        assertEq(pending, _newMakerRatios());
        assertEq(executableAt, uint48(block.timestamp) + TIMELOCK_DELAY);
        assertMakerMarginRatios(mr, defaultMakerRatios(), "active unchanged by scheduling");
    }

    function test_cancelMakerMarginRatios_ClearsPendingWithoutActivating() public {
        uint48 executableAt = uint48(block.timestamp) + TIMELOCK_DELAY;
        vm.prank(users.owner);
        mr.scheduleMakerMarginRatios(_newMakerRatios());

        vm.expectEmit(address(mr));
        emit MarginRatios.MakerMarginRatiosCancelled(_newMakerRatios(), executableAt);
        vm.prank(users.owner);
        mr.cancelMakerMarginRatios();

        assertMakerMarginRatios(mr, defaultMakerRatios(), "unchanged after cancel");
        (, uint48 pendingAt) = mr.pendingMakerRatios();
        assertEq(pendingAt, 0, "pending cleared after cancel");

        // a cancelled update can no longer execute, and a cancelled slot can be rescheduled
        vm.warp(executableAt);
        vm.expectRevert(MarginRatios.NoPendingUpdate.selector);
        vm.prank(users.owner);
        mr.executeMakerMarginRatios();
        vm.prank(users.owner);
        mr.scheduleMakerMarginRatios(_newMakerRatios());
    }

    function test_cancelTakerMarginRatios_ClearsPendingAndKeepsActive() public {
        vm.prank(users.owner);
        mr.scheduleTakerMarginRatios(_newTakerRatios());

        vm.expectEmit(address(mr));
        emit MarginRatios.TakerMarginRatiosCancelled(_newTakerRatios(), uint48(block.timestamp) + TIMELOCK_DELAY);
        vm.prank(users.owner);
        mr.cancelTakerMarginRatios();

        (MarginRatios.Ratios memory pending, uint48 executableAt) = mr.pendingTakerRatios();
        assertEq(pending, MarginRatios.Ratios(0, 0, 0));
        assertEq(executableAt, 0, "pending update not cleared");
        assertTakerMarginRatios(mr, defaultTakerRatios(), "unchanged after cancel");

        // a cancelled slot can be rescheduled
        vm.prank(users.owner);
        mr.scheduleTakerMarginRatios(_newTakerRatios());
    }

    function test_executeMakerMarginRatios_ActivatesTupleAtomicallyAndClearsPending() public {
        vm.prank(users.owner);
        mr.scheduleMakerMarginRatios(_newMakerRatios());
        vm.prank(users.owner);
        mr.scheduleTakerMarginRatios(_newTakerRatios());
        (MarginRatios.Ratios memory pendingTaker, uint48 takerAt) = mr.pendingTakerRatios();
        skip(TIMELOCK_DELAY);
        assertMakerMarginRatios(mr, defaultMakerRatios(), "maturity alone is inert");
        assertTakerMarginRatios(mr, defaultTakerRatios(), "maturity alone is inert");

        vm.expectEmit(address(mr));
        emit MarginRatios.MakerMarginRatiosSet(_newMakerRatios());
        vm.expectEmit(address(mr));
        emit MarginRatios.MakerMarginRatiosExecuted(_newMakerRatios(), uint48(block.timestamp));
        vm.prank(users.attacker);
        mr.executeMakerMarginRatios();

        assertMakerMarginRatios(mr, _newMakerRatios(), "active after execute");
        (MarginRatios.Ratios memory pending, uint48 executableAt) = mr.pendingMakerRatios();
        assertEq(pending, MarginRatios.Ratios(0, 0, 0));
        assertEq(executableAt, 0, "pending update not cleared");
        (MarginRatios.Ratios memory takerAfter, uint48 takerAtAfter) = mr.pendingTakerRatios();
        assertEq(takerAfter, pendingTaker, "taker lane changed");
        assertEq(takerAtAfter, takerAt, "taker lane deadline changed");
        assertTakerMarginRatios(mr, defaultTakerRatios(), "maker execution leaves taker active tuple unchanged");
        vm.expectRevert(MarginRatios.NoPendingUpdate.selector);
        mr.executeMakerMarginRatios();

        // once executed, the slot is free for the next update
        vm.prank(users.owner);
        mr.scheduleMakerMarginRatios(defaultMakerRatios());
    }

    function test_executeTakerMarginRatios_AtExactMaturity() public {
        vm.prank(users.owner);
        mr.scheduleTakerMarginRatios(_newTakerRatios());
        skip(TIMELOCK_DELAY);
        vm.expectEmit(address(mr));
        emit MarginRatios.TakerMarginRatiosSet(_newTakerRatios());
        vm.expectEmit(address(mr));
        emit MarginRatios.TakerMarginRatiosExecuted(_newTakerRatios(), uint48(block.timestamp));
        vm.prank(users.attacker);
        mr.executeTakerMarginRatios();
        assertTakerMarginRatios(mr, _newTakerRatios(), "exact maturity");
        (MarginRatios.Ratios memory pending, uint48 pendingAt) = mr.pendingTakerRatios();
        assertEq(pending, MarginRatios.Ratios(0, 0, 0));
        assertEq(pendingAt, 0);
        assertMakerMarginRatios(mr, defaultMakerRatios(), "taker execution leaves maker tuple unchanged");
        vm.expectRevert(MarginRatios.NoPendingUpdate.selector);
        mr.executeTakerMarginRatios();
    }

    function test_executeTakerMarginRatios_MaturedUpdateStaysExecutable() public {
        vm.prank(users.owner);
        mr.scheduleTakerMarginRatios(_newTakerRatios());
        skip(TIMELOCK_DELAY + 365 days);

        vm.prank(users.attacker);
        mr.executeTakerMarginRatios();

        assertTakerMarginRatios(mr, _newTakerRatios(), "long after maturity");
    }

    function test_pendingLanes_FollowCurrentOwnerWithoutChangingOtherLane() public {
        vm.startPrank(users.owner);
        mr.scheduleMakerMarginRatios(_newMakerRatios());
        mr.scheduleTakerMarginRatios(_newTakerRatios());
        mr.transferOwnership(users.perpOwner);
        vm.stopPrank();
        (MarginRatios.Ratios memory takerPending, uint48 takerAt) = mr.pendingTakerRatios();

        vm.expectRevert(Ownable.Unauthorized.selector);
        vm.prank(users.owner);
        mr.cancelMakerMarginRatios();
        vm.expectRevert(Ownable.Unauthorized.selector);
        vm.prank(users.owner);
        mr.cancelTakerMarginRatios();

        vm.prank(users.perpOwner);
        mr.cancelMakerMarginRatios();
        (MarginRatios.Ratios memory takerAfter, uint48 takerAtAfter) = mr.pendingTakerRatios();
        assertEq(takerAfter, takerPending, "cancel crossed lanes");
        assertEq(takerAtAfter, takerAt, "cancel changed other lane deadline");
        assertMakerMarginRatios(mr, defaultMakerRatios(), "owner transfer and cancel preserve active maker tuple");

        vm.expectRevert(Ownable.Unauthorized.selector);
        vm.prank(users.owner);
        mr.scheduleMakerMarginRatios(_newMakerRatios());
        vm.prank(users.perpOwner);
        mr.scheduleMakerMarginRatios(_newMakerRatios());
        vm.prank(users.perpOwner);
        mr.cancelTakerMarginRatios();
        vm.expectRevert(Ownable.Unauthorized.selector);
        vm.prank(users.owner);
        mr.scheduleTakerMarginRatios(_newTakerRatios());
        vm.prank(users.perpOwner);
        mr.scheduleTakerMarginRatios(_newTakerRatios());
        assertTakerMarginRatios(mr, defaultTakerRatios(), "ownership does not activate pending tuples");
    }

    function test_scheduleMarginRatios_RejectsUnrepresentableDeadline() public {
        vm.warp(uint256(type(uint48).max) - TIMELOCK_DELAY);
        vm.prank(users.owner);
        mr.scheduleMakerMarginRatios(_newMakerRatios());
        (, uint48 executableAt) = mr.pendingMakerRatios();
        assertEq(executableAt, type(uint48).max, "last representable deadline");
        vm.prank(users.owner);
        mr.cancelMakerMarginRatios();

        skip(1);
        vm.expectRevert(abi.encodeWithSignature("Panic(uint256)", 0x11));
        vm.prank(users.owner);
        mr.scheduleMakerMarginRatios(_newMakerRatios());
        vm.expectRevert(abi.encodeWithSignature("Panic(uint256)", 0x11));
        vm.prank(users.owner);
        mr.scheduleTakerMarginRatios(_newTakerRatios());
    }

    // Helpers

    /// @dev A valid maker tuple below the defaults.
    function _newMakerRatios() internal pure returns (MarginRatios.Ratios memory) {
        return MarginRatios.Ratios(0.95e6, 0.85e6, 0.75e6);
    }

    /// @dev A valid taker tuple above the defaults.
    function _newTakerRatios() internal pure returns (MarginRatios.Ratios memory) {
        return MarginRatios.Ratios(0.2e6, 0.06e6, 0.03e6);
    }

    /// @dev The four ways a tuple can break init > liq > backstop.
    function _invalidRatios(uint256 i) internal pure returns (MarginRatios.Ratios memory) {
        if (i == 0) return MarginRatios.Ratios(3, 3, 1);
        if (i == 1) return MarginRatios.Ratios(2, 3, 1);
        if (i == 2) return MarginRatios.Ratios(3, 1, 1);
        return MarginRatios.Ratios(3, 1, 2);
    }
}

contract MarginRatiosMarketTest is Base {
    function test_moduleEpochs_DetachedAndSharedActivationIsInstanceLocal() public {
        IPerp second = createPerp(modules);
        openMaker1();
        openTaker1();
        vm.prank(users.maker1);
        second.openMaker(maker1Params());
        vm.prank(users.taker1);
        uint256 secondTaker = second.openTaker(taker1Params());

        MarginRatios incoming = new MarginRatios(
            users.owner, TIMELOCK_DELAY, defaultMakerRatios(), MarginRatios.Ratios(0.95e6, 0.9e6, 0.85e6)
        );
        vm.label(address(incoming), "incomingRatios");
        MarginRatios.Ratios memory detachedTuple = MarginRatios.Ratios(0.8e6, 0.7e6, 0.6e6);
        MarginRatios.Ratios memory sharedTuple = MarginRatios.Ratios(0.3e6, 0.2e6, 0.1e6);
        vm.prank(users.owner);
        MarginRatios(address(marginRatios)).scheduleTakerMarginRatios(detachedTuple);
        vm.prank(users.owner);
        incoming.scheduleTakerMarginRatios(sharedTuple);
        assertFalse(perp.previewPosition(posIds.taker1).liquidatable, "outgoing active tuple witness");
        assertFalse(second.previewPosition(secondTaker).liquidatable, "shared outgoing active tuple witness");

        vm.startPrank(address(governor));
        perp.setMarginRatiosModule(incoming);
        second.setMarginRatiosModule(incoming);
        vm.stopPrank();
        assertTrue(perp.previewPosition(posIds.taker1).liquidatable, "replacement did not select incoming active tuple");
        assertTrue(second.previewPosition(secondTaker).liquidatable, "replacement applied pending tuple");
        skip(TIMELOCK_DELAY);
        assertTrue(_liquidatableWithHealthWitness(perp, posIds.taker1), "mature incoming proposal is inert");
        assertTrue(_liquidatableWithHealthWitness(second, secondTaker), "shared proposal is not auto-activated");

        vm.prank(users.attacker);
        MarginRatios(address(marginRatios)).executeTakerMarginRatios();
        assertTrue(perp.previewPosition(posIds.taker1).liquidatable, "detached execution affected first market");
        assertTrue(second.previewPosition(secondTaker).liquidatable, "detached execution affected second market");
        (MarginRatios.Ratios memory pending, uint48 incomingAt) = incoming.pendingTakerRatios();
        assertEq(pending, sharedTuple, "rotation migrated a different instance's proposal");
        assertEq(incomingAt, uint48(block.timestamp), "incoming activation deadline changed");

        vm.prank(users.attacker);
        incoming.executeTakerMarginRatios();
        assertFalse(perp.previewPosition(posIds.taker1).liquidatable, "shared activation missed first market");
        assertFalse(second.previewPosition(secondTaker).liquidatable, "shared activation missed second market");

        vm.prank(address(governor));
        perp.setMarginRatiosModule(marginRatios);
        assertTrue(
            perp.previewPosition(posIds.taker1).liquidatable, "reattachment did not use activated outgoing tuple"
        );
        assertFalse(second.previewPosition(secondTaker).liquidatable, "reattachment changed the other market");
    }

    function _liquidatableWithHealthWitness(IPerp market, uint256 id) internal view returns (bool) {
        PositionPreview memory pv = market.previewPosition(id);
        assertGt(pv.nominalLiqFee, 0, "health witness omits the liquidation fee");
        int256 feeAdjustedEquity = pv.equity - int256(pv.nominalLiqFee);
        assertGt(
            feeAdjustedEquity * int256(uint256(E6)), int256(pv.value * 0.2e6), "lower active tuple would liquidate"
        );
        assertLt(
            feeAdjustedEquity * int256(uint256(E6)), int256(pv.value * 0.7e6), "upper active tuple would be healthy"
        );
        return pv.liquidatable;
    }
}
