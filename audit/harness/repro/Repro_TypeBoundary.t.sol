// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../../test/Base.sol";
import {Perp} from "../../../src/Perp.sol";
import {USDC} from "../../../src/libraries/Constants.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";
import "../../../src/libraries/Structs.sol";
import "../../../src/libraries/Errors.sol";

/// @title Repro_TypeBoundary
/// @notice PoC for mechanism M (rd3-M-19): `backstopMaker` casts the fee-settled maker margin to uint128
///         (`(marginBefore + marginIn).toUint256().toUint128()`) BEFORE its post-deposit health gate. When the
///         settled margin is still negative, that downcast reverts with the type-boundary `SafeCastLib.Overflow`
///         instead of letting the signed net-equity health check decide — so a backstopper is forced to first
///         repay the entire gross settled deficit rather than restoring signed equity.
///
///         Authored against the pre-audit baseline (bug PRESENT): the test PASSES iff the vulnerability is
///         present, i.e. it asserts the deposit is rejected by the unsigned-margin `Overflow` rather than by the
///         health gate. After the fix (fold the residual deficit into the signed USD delta), the same call is
///         governed by the health gate and reverts `MarginRatioTooLow` for an under-sized deposit / succeeds for
///         a sufficient one — never `Overflow`. The flip is therefore: baseline reverts `Overflow`; fixed does
///         not.
contract Repro_TypeBoundary is Base {
    IBeacon internal beacon;
    Perp internal perp;

    function setUp() public override {
        super.setUp();
        (IBeacon b, Perp p,) = deployBeaconAndPerp();
        beacon = b;
        perp = p;
    }

    function _setIndex(uint256 idx) internal {
        vm.mockCall(address(beacon), abi.encodeWithSignature("index()"), abi.encode(idx));
    }

    /// @dev Open the maker whose taker-facing leg loses when the index rises, then drain funding for a long
    /// interval so its settled margin goes deeply negative (backstop-eligible).
    function _distressedMaker() internal returns (uint256 m1) {
        m1 = openMaker(perp, makeAddr("m1o"), makeAddr("m1h"), 100e6, 335000000, 38700, 39540);
        openMaker(perp, makeAddr("m2o"), makeAddr("m2h"), 100e6, 70000000, 36870, 40950);
        openTaker(perp, makeAddr("v"), makeAddr("v"), 10e6, 0.4e6); // long, consumes maker1 liquidity

        _setIndex(INITIAL_INDEX * 3 / 2);
        perp.touch();
        skip(1 hours);
        perp.touch();
        skip(12 weeks); // heavy funding drain -> maker1 settled margin << 0
        perp.touch();
    }

    function _tryBackstopMaker(uint256 posId, uint128 marginIn) internal returns (bool ok, bytes4 reason) {
        address bs = makeAddr("backstopper");
        deal(USDC, bs, marginIn);
        vm.startPrank(bs);
        SafeTransferLib.safeApprove(USDC, address(perp), marginIn);
        try perp.backstopMaker(posId, marginIn, bs) {
            ok = true;
        } catch (bytes memory err) {
            ok = false;
            reason = bytes4(err);
        }
        vm.stopPrank();
    }

    /// rd3-M-19 — a backstop deposit below the gross settled deficit is rejected by the unsigned-margin
    /// downcast (`SafeCastLib.Overflow`) rather than by the position's health gate. In this market the maker's
    /// gross settled deficit is ~550-600 USDC and its health is restored at ~625 USDC; on baseline every deposit
    /// below the gross deficit reverts with the type-boundary `Overflow` (verified across 100e6..500e6), hiding
    /// the real (health) reason and forcing the backstopper to first fund the entire gross deficit. The fix
    /// folds the residual deficit into the signed USD delta, so the same deposit is instead governed by the
    /// health gate (reverts `MarginRatioTooLow`, never `Overflow`); a sufficient deposit (>= ~625e6) succeeds.
    function test_rd3_M_19_recap_blocked_by_unsigned_downcast() public {
        uint256 m1 = _distressedMaker();

        (bool ok, bytes4 reason) = _tryBackstopMaker(m1, 300e6);

        assertFalse(ok, "backstop is rejected");
        // Bug present: the type-boundary cast fires before the health gate.
        assertEq(reason, SafeCastLib.Overflow.selector, "rejected by unsigned-margin Overflow, not the health gate");
    }
}
