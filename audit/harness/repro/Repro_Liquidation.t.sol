// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../../test/Base.sol";
import {Perp} from "../../../src/Perp.sol";
import {USDC, MIN_OPENING_MARGIN, Q96} from "../../../src/libraries/Constants.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";
import "../../../src/libraries/Structs.sol";
import "../../../src/libraries/Errors.sol";

/// @title Repro_Liquidation
/// @notice Foundry PoCs for Mechanism N — "Unblockable Liquidation Fallback" (findings rd1-M-11 and
///         rd1-M-19). Unlike the bug-PRESENT repro suites, these are FIX-branch validations: each test
///         asserts the FIXED behavior (the liquidation completes) and PASSES on this branch. The
///         both-ways flip is verified out of band by reverting the fix (documented per test): on the
///         pre-fix baseline each of these liquidations REVERTS for the specific reason noted, leaving the
///         position stuck.
///
/// ERC20-blacklist simulation: TestnetUSDC has no blacklist, so a non-receiving owner is simulated with
/// `vm.mockCallRevert` on `USDC.transfer(owner, *)` — exactly the failure mode a USDC blacklist produces
/// at the SafeTransferLib call site. The mock matches on the (selector, owner) prefix, so it reverts any
/// amount sent to the owner and nothing else. `vm.clearMockedCalls()` lifts the "blacklist".
contract Repro_Liquidation is Base {
    using FixedPointMathLib for *;
    using SafeCastLib for *;

    IBeacon internal beacon;
    Perp internal perp;

    address internal victim;
    address internal liqRec;
    address internal stranger;

    // transfer(address,uint256) selector.
    bytes4 internal constant TRANSFER_SEL = 0xa9059cbb;

    function setUp() public override {
        super.setUp();
        (IBeacon b, Perp p,) = deployBeaconAndPerp();
        beacon = b;
        perp = p;

        victim = makeAddr("repro_victim");
        liqRec = makeAddr("repro_liqRec");
        stranger = makeAddr("repro_stranger");
    }

    /* ------------------------------------------------------------------ helpers */

    function _setIndex(uint256 idx) internal {
        vm.mockCall(address(beacon), abi.encodeWithSignature("index()"), abi.encode(idx));
    }

    function _openBook() internal returns (uint256 m1, uint256 m2) {
        m1 = openMaker(perp, makeAddr("m1o"), makeAddr("m1h"), 100e6, 335000000, 38700, 39540);
        m2 = openMaker(perp, makeAddr("m2o"), makeAddr("m2h"), 100e6, 70000000, 36870, 40950);
    }

    function _drain(uint256 idx, uint256 t1, uint256 t2) internal {
        _setIndex(idx);
        perp.touch();
        skip(t1);
        perp.touch();
        skip(t2);
        perp.touch();
    }

    function _fullTaker(uint256 id) internal view returns (uint128) {
        return int256(position(perp, id).delta.amount0()).abs().toUint128();
    }

    /// @dev Simulate a USDC blacklist: any `transfer(to, *)` reverts (as a blacklisted recipient would).
    function _blacklist(address to) internal {
        vm.mockCallRevert(USDC, abi.encodeWithSelector(TRANSFER_SEL, to), "USDC: recipient blacklisted");
    }

    /// @dev Lift the simulated blacklist (also clears the index mock, no longer needed post-liquidation).
    function _unblacklist() internal {
        vm.clearMockedCalls();
    }

    /* ==================================================================== rd1-M-11 (taker) */

    /// rd1-M-11: Blacklisted users are not liquidatable — TAKER owner cannot receive USDC.
    ///
    /// Baseline (fix reverted): `liquidateTaker` pays the residual out to the owner inline via
    /// `SafeTransferLib.safeTransfer(USDC, owner, ...)`; with the owner blacklisted that reverts
    /// `TransferFailed()`, so the WHOLE liquidation reverts and the position is permanently un-liquidatable.
    /// Verified: with the `payoutOrEscrow` fix removed this test reverts at the `perp.liquidateTaker` call.
    ///
    /// Fixed: the payout is caught and escrowed to `claimable[owner]`; the liquidation completes, the NFT
    /// is burned, and the owner later pulls exactly the escrowed amount (a non-owner cannot).
    function test_rd1_M_11_blacklisted_taker_owner_liquidatable() public {
        _openBook();
        uint256 vPos = openTaker(perp, victim, victim, 10e6, 0.4e6); // long, owner == victim

        // Mild drain: below the 5% liq threshold, but with a positive residual so the owner IS owed a payout.
        _drain(INITIAL_INDEX * 11 / 20, 1 hours, 1 days);

        uint128 full = _fullTaker(vPos);

        // --- Control path: a NON-blacklisted owner receives the residual directly. This pins down exactly
        //     what the owner is owed, so we can prove the escrow equals it (no value creation). ---
        uint256 ctrl = vm.snapshotState();
        uint256 ownerBal0 = usdc.balanceOf(victim);
        vm.prank(liqRec);
        perp.liquidateTaker(vPos, liqRec, full);
        uint256 owedResidual = usdc.balanceOf(victim) - ownerBal0;
        assertGt(owedResidual, 0, "positive residual: owner is owed a payout");
        assertEq(perp.solvencyState().badDebt, 0, "clean positive-residual close (no socialization)");
        vm.revertToState(ctrl);

        // --- Blacklisted path: identical liquidation, but the owner cannot receive USDC. ---
        _blacklist(victim);

        uint256 perpBefore = usdc.balanceOf(address(perp));
        uint256 liqRecBefore = usdc.balanceOf(liqRec);

        // Completes despite the blacklisted owner (baseline: reverts here on the inline owner payout).
        vm.prank(liqRec);
        perp.liquidateTaker(vPos, liqRec, full);

        // Position fully liquidated & burned.
        assertFalse(_exists(vPos), "position cleared");

        uint256 escrow = perp.claimable(victim);
        assertGt(escrow, 0, "owner payout escrowed, not lost");

        // --- No value creation / solvency (escrow is an obligation, not a leak) ---
        // The escrow equals EXACTLY what the un-blacklisted owner received in the control path: not a wei more.
        assertEq(escrow, owedResidual, "escrow == residual owed (no value creation)");
        // The owner payout never left the contract; only the liquidation fee did.
        uint256 liqFeeOut = usdc.balanceOf(liqRec) - liqRecBefore;
        assertEq(perpBefore - usdc.balanceOf(address(perp)), liqFeeOut, "only liq fee left; payout retained");
        // The escrow is fully backed by USDC actually held by the contract.
        assertGe(usdc.balanceOf(address(perp)), escrow, "escrow backed by contract USDC");

        // --- Owner (and only owner) can pull the escrow after being un-blacklisted ---
        _unblacklist();

        // A non-owner cannot claim the owner's escrow.
        vm.prank(stranger);
        vm.expectRevert(NothingToClaim.selector);
        perp.claim();

        uint256 ownerBefore = usdc.balanceOf(victim);
        vm.prank(victim);
        uint256 claimed = perp.claim();

        assertEq(claimed, escrow, "owner pulls exactly the escrowed amount");
        assertEq(usdc.balanceOf(victim) - ownerBefore, escrow, "escrow delivered to owner");
        assertEq(perp.claimable(victim), 0, "claim zeroes the escrow");

        // Second claim reverts (nothing left).
        vm.prank(victim);
        vm.expectRevert(NothingToClaim.selector);
        perp.claim();
    }

    /// @dev The MAKER owner-payout is protected by the same `payoutOrEscrow` change (PerpLogic maker-close
    /// branch), so a blacklisted maker owner is likewise unblockable. It is not reproduced as a standalone
    /// PoC here because the only maker-liquidation branch that pays the owner requires the position to reach
    /// amount0()==0 at removal (a delta-neutral maker), and a delta-neutral maker cannot be driven below its
    /// liquidation threshold by funding — any directional exposure that makes a maker liquidatable instead
    /// routes it to the taker-conversion branch (which keeps the NFT and pays nothing). The maker
    /// liquidation path is exercised directly by the rd1-M-19 PoC below, and the converted position is a
    /// taker whose blacklisted-owner close is exactly the rd1-M-11 (taker) case above.

    /* ==================================================================== rd1-M-19 (maker) */

    /// rd1-M-19: Maker liquidation can get stuck on an internal invariant.
    ///
    /// Baseline (fix reverted): a partial maker liquidation whose residual margin would go negative reverts
    /// `NegativeMargin()` at the `if (netMargin < 0) revert NegativeMargin();` check — the maker is stuck.
    /// Verified: with the fallback removed this test reverts `NegativeMargin` at `perp.liquidateMaker`.
    ///
    /// Fixed: the negative residual is booked as bad debt (and the fee capped), so the partial liquidation
    /// always completes.
    function test_rd1_M_19_maker_liquidation_negative_residual_completes() public {
        _openBook();
        // A taker consumes maker1's long capacity so funding accrues against maker1's perp exposure.
        openTaker(perp, makeAddr("m19taker"), makeAddr("m19taker"), 10e6, 0.4e6);

        // Heavy, long funding drain: maker1's settled margin goes negative (before any liq fee).
        _setIndex(INITIAL_INDEX * 3 / 2);
        perp.touch();
        skip(1 hours);
        perp.touch();
        skip(2 weeks);
        perp.touch();

        // Partial removal: stays in the `maker.liquidity != 0` branch where the baseline reverts.
        uint128 fullLiq = makerDetails(perp, 1).liquidity;
        uint128 liqAmt = fullLiq / 100;
        uint128 badDebtBefore = perp.solvencyState().badDebt;

        // Completes (baseline: reverts NegativeMargin here).
        vm.prank(liqRec);
        perp.liquidateMaker(1, liqRec, liqAmt);

        // Position survives (partial), residual margin clamped to zero, shortfall socialized as bad debt.
        assertEq(makerDetails(perp, 1).liquidity, fullLiq - liqAmt, "partial liquidity removed");
        assertEq(position(perp, 1).margin, 0, "residual margin clamped to zero");
        assertGt(perp.solvencyState().badDebt, badDebtBefore, "negative residual booked as bad debt");
    }

    /* ------------------------------------------------------------------ view helpers */

    function _exists(uint256 posId) internal view returns (bool ok) {
        try perp.ownerOf(posId) returns (address) {
            ok = true;
        } catch {
            ok = false;
        }
    }
}
