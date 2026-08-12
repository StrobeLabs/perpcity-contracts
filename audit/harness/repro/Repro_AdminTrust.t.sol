// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../../test/Base.sol";
import {Perp} from "../../../src/Perp.sol";
import {MIN_TIMELOCK} from "../../../src/libraries/Constants.sol";
import "../../../src/libraries/Errors.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";
import {IModuleRegistry} from "../../../src/interfaces/IModuleRegistry.sol";
import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";
import {IFees} from "../../../src/interfaces/modules/IFees.sol";
import {Fees} from "../../../test/mocks/Fees.sol";

/// @dev A contract with code that does not implement any module interface. Used to prove the setter interface probe
///      (rd3-L-08) rejects an incompatible contract, not just a zero address / EOA.
contract NotAModule {}

/// @dev Verification harness for mechanisms O (module trust surface) and P (timelock lifecycle).
///
/// O — ModuleRegistry.unregisterModule (rd2-M-04) and Perp module-setter validation (rd3-L-08).
/// P — nonzero minimum timelock (rd1-L-05) and owner-epoch scoping of queued actions (rd2-I-05).
///
/// These are Low/Med/Info admin-surface findings with no runtime exploit (reproduced_count = 0). Each test asserts the
/// hardened invariant; the "flip" is verified by reverting the corresponding source hunk (documented in PR/O_P.md).
contract ReproAdminTrust is Base {
    Perp internal perp;

    function setUp() public override {
        super.setUp();
        (, perp,) = deployBeaconAndPerp();
    }

    // Queue `data`, mature the timelock, and return so the caller can execute in the same test.
    function _queue(bytes memory data) internal {
        vm.prank(perp.owner());
        perp.submit(data);
        skip(perp.timelock());
    }

    /* ----------------------------- O: rd2-M-04 (registry revocation) ----------------------------- */

    function test_O_rd2M04_unregisterRevokesApproval() public {
        IModuleRegistry.Module t = IModuleRegistry.Module.Pricing;
        address module = address(pricing);

        vm.prank(owner);
        moduleRegistry.registerModule(t, module);
        assertTrue(moduleRegistry.modules(t, module), "registered");

        vm.expectEmit(false, false, false, true);
        emit IModuleRegistry.ModuleUnregistered(t, module);
        vm.prank(owner);
        moduleRegistry.unregisterModule(t, module);

        assertFalse(moduleRegistry.modules(t, module), "revoked");
    }

    function test_O_rd2M04_unregisterOnlyOwner() public {
        vm.expectRevert(Ownable.Unauthorized.selector);
        moduleRegistry.unregisterModule(IModuleRegistry.Module.Pricing, address(pricing));
    }

    /* ----------------------------- O: rd3-L-08 (setter validation) ----------------------------- */

    function test_O_rd3L08_setterRejectsEoa() public {
        // A zero-code address (EOA / accidental zero-ish address) fails the code-presence check.
        bytes memory data = abi.encodeCall(Perp.setFeesModule, (IFees(makeAddr("eoaModule"))));
        _queue(data);
        vm.expectRevert(InvalidModule.selector);
        perp.setFeesModule(IFees(makeAddr("eoaModule")));
    }

    function test_O_rd3L08_setterRejectsWrongInterface() public {
        // A contract *with code* that does not implement IFees fails the trial-call interface probe.
        IFees bad = IFees(address(new NotAModule()));
        bytes memory data = abi.encodeCall(Perp.setFeesModule, (bad));
        _queue(data);
        vm.expectRevert(InvalidModule.selector);
        perp.setFeesModule(bad);
    }

    function test_O_rd3L08_setterAcceptsValidModule() public {
        IFees good = IFees(address(new Fees()));
        bytes memory data = abi.encodeCall(Perp.setFeesModule, (good));
        _queue(data);
        perp.setFeesModule(good);
        (, IFees fees_,,,,) = perp.modules();
        assertEq(address(fees_), address(good), "installed");
    }

    /* ----------------------------- P: rd1-L-05 (nonzero minimum timelock) ----------------------------- */

    function test_P_rd1L05_timelockNonzeroByDefault() public view {
        assertEq(perp.timelock(), MIN_TIMELOCK, "created with nonzero delay");
        assertGt(perp.timelock(), 0, "not zero");
    }

    function test_P_rd1L05_sameBlockExecuteReverts() public {
        // Queue and immediately execute in the same block: the nonzero delay forbids it.
        bytes memory data = abi.encodeCall(Perp.setTimelock, (2 days));
        vm.prank(perp.owner());
        perp.submit(data);
        vm.expectRevert(TimelockNotExpired.selector);
        perp.setTimelock(2 days);
    }

    function test_P_rd1L05_setTimelockBelowFloorReverts() public {
        bytes memory data = abi.encodeCall(Perp.setTimelock, (0));
        _queue(data);
        vm.expectRevert(TimelockTooLow.selector);
        perp.setTimelock(0);
    }

    /* ----------------------------- P: rd2-I-05 (owner-epoch scoping) ----------------------------- */

    function test_P_rd2I05_queuedActionDiesOnOwnerTransfer() public {
        address oldOwner = perp.owner();
        address newOwner = makeAddr("newPerpOwner");

        IFees good = IFees(address(new Fees()));
        bytes memory data = abi.encodeCall(Perp.setFeesModule, (good));

        // Old owner queues and matures the action.
        vm.prank(oldOwner);
        perp.submit(data);
        skip(perp.timelock());

        // Ownership changes hands.
        vm.prank(oldOwner);
        perp.transferOwnership(newOwner);

        // The grandfathered action no longer executes under the new owner.
        vm.expectRevert(StaleOwnerEpoch.selector);
        perp.setFeesModule(good);

        // The new owner can resubmit the same action and execute it in the new epoch.
        vm.prank(newOwner);
        perp.submit(data);
        skip(perp.timelock());
        perp.setFeesModule(good);
        (, IFees fees_,,,,) = perp.modules();
        assertEq(address(fees_), address(good), "new owner executes");
    }
}
