// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../../test/Base.sol";
import {Perp} from "../../../src/Perp.sol";
import {USDC, MIN_OPENING_MARGIN, Q96} from "../../../src/libraries/Constants.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "../../../src/libraries/Structs.sol";
import "../../../src/libraries/Errors.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";
import {IProofUpdatable} from "@strobe/beacons/src/interfaces/IProofUpdatable.sol";
import {ECDSAVerifier} from "@strobe/beacons/src/verifiers/ECDSA/ECDSAVerifier.sol";

/// @notice Reproductions for the "capacity" execution region.
///
/// All four findings share one root theme: the protocol's *reported* capacity
/// (s.cap, maker.capacity) and its utilization guard (checkUtilization) do not
/// faithfully track the liquidity that is actually *executable* for the trade a
/// user needs to make. Each test below drives the market into a state that is
/// "utilization-valid" yet either blocks a needed trade or mis-accounts
/// capacity, and asserts that the bad outcome occurs at this baseline commit.
contract Repro_Capacity is Base {
    Perp internal perp;
    IBeacon internal beacon;

    // Out-of-range (above-price) maker range, roughly 55..60 (multiples of TICK_SPACING = 30).
    int24 internal constant OOR_TICK_LOWER = 40080; // ~55
    int24 internal constant OOR_TICK_UPPER = 40950; // ~60

    address internal ALICE = makeAddr("alice");
    address internal BOB = makeAddr("bob");
    address internal CAROL = makeAddr("carol");

    function setUp() public override {
        super.setUp();
        (beacon, perp,) = deployBeaconAndPerp();
    }

    /// @dev Push a new index into the beacon WITHOUT moving the pool. The verifier's authorized SIGNER is `owner`
    ///      (see Base.deployAndRegisterBeacon), whose key we recover with makeAddrAndKey. First update uses nonce 1.
    function _setBeaconIndex(uint256 newIndex) internal {
        ECDSAVerifier verifier = ECDSAVerifier(address(IProofUpdatable(address(beacon)).verifier()));
        (, uint256 ownerPk) = makeAddrAndKey("owner");

        uint256[] memory measurement = new uint256[](1);
        measurement[0] = newIndex;
        uint256 nonce = 1;

        (uint8 v, bytes32 r, bytes32 s) = vm.sign(ownerPk, verifier.digest(measurement, nonce));
        IProofUpdatable(address(beacon)).update(abi.encodePacked(r, s, v), abi.encode(measurement, nonce));
    }

    /* ----------------------------------------------------------------------- */
    /* rd1-H-05: Validations can prevent AMM/index convergence                 */
    /* ----------------------------------------------------------------------- */

    /// rd1-H-05 — Validations can prevent AMM/index convergence
    ///
    /// A hard price-impact validation rejects a directional taker trade even when that trade would pull the AMM
    /// back TOWARD the index — the exact "corrective / convergence" trade the finding says the protocol must not
    /// refuse. The baseline band is anchored to the AMM's own EMA (emaAmm), not the beacon, so a trade that
    /// strictly reduces |ammPrice - index| but leaves the emaAmm-centered band is rejected.
    ///
    /// Construction: displace the index BELOW the AMM (AMM/emaAmm ~50, index ~40) so the baseline band is
    /// ~[45, 55]. A well-funded short pushes the AMM DOWN toward the index (~50 -> ~42): |amm-index| shrinks from
    /// ~10 to ~2 (convergence), yet 42 < 45 leaves the emaAmm band, so the baseline reverts PriceImpactTooHigh.
    /// The actor is funded so the ONLY baseline failure mode is the price-impact bound (never a margin/health
    /// error). After the index-anchored + toward-index fix, this convergence swap is admitted and the openTaker
    /// succeeds, so this expect-revert no longer holds (the test flips).
    function test_rd1_H_05_validations_block_amm_moving_trade() public {
        // Single maker straddling the initial price (~50), range ~40..60. Pool and EMAs sit at ~50.
        openMaker(perp);

        // Displace the index below the AMM WITHOUT moving the pool: beacon now reports ~40 while the AMM and its
        // EMA remain ~50. The baseline (emaAmm-anchored) band is therefore ~[45, 55].
        _setBeaconIndex(INITIAL_INDEX * 4 / 5); // 40 * Q96

        // A short consuming 3/4 of short-side capacity is fully fillable (liquidity exists down to the lower tick
        // ~40) and pushes the AMM DOWN from ~50 to ~42 — a strict reduction of |ammPrice - index|.
        Capacity memory cap = perp.capacity();
        assertGt(cap.short, 0, "expected short capacity");
        int256 shortDelta = -int256(uint256(cap.short) * 3 / 4);

        // Fund the actor generously so the sole baseline failure mode is the price-impact bound.
        uint128 margin = 1e12;
        deal(USDC, ALICE, margin);
        vm.startPrank(ALICE);
        SafeTransferLib.safeApprove(USDC, address(perp), margin);

        // Baseline: the convergence (toward-index) swap is refused purely by the price-impact validation.
        vm.expectRevert(PriceImpactTooHigh.selector);
        perp.openTaker(
            OpenTakerParams({holder: ALICE, margin: margin, perpDelta: shortDelta, amt1Limit: 0})
        );
        vm.stopPrank();
    }

    /* ----------------------------------------------------------------------- */
    /* rd2-H-04: Transient-price maker cycles under-account capacity           */
    /* ----------------------------------------------------------------------- */

    /// rd2-H-04 — Transient-price maker cycles under-account capacity below executable liquidity
    ///
    /// adjustMaker() debited capacity by prorating the maker's *stored* capacity
    /// (basis = the AMM price when the liquidity was added) but re-credited by
    /// freshly calling calcCapacity() at the *current* AMM price. After a price
    /// move those were not inverse: a benign remove+re-add of the same liquidity
    /// ratcheted stored capacity below what the (unchanged) pool liquidity
    /// supports.
    ///
    /// Mechanism D (change 2) makes debit and credit share ONE basis — the stored
    /// per-maker capacity, prorated by the liquidity fraction — so an identical
    /// remove + re-add is EXACTLY inverse. The flip: baseline ratchets
    /// capAfter.long strictly below capBefore.long; the fix restores it exactly,
    /// so the inverse-flip assertion is `assertEq`, not `assertLt`.
    ///
    /// (The taker size is kept small — 0.1 perp — so that a half-liquidity remove
    /// stays above outstanding OI. With capacity now measured as close-executable
    /// depth, stripping half the liquidity backing a *large* long is correctly a
    /// utilization violation; this finding is about the accounting round-trip, not
    /// about stripping executable depth, which rd2-H-07 covers.)
    function test_rd2_H_04_removeReadd_ratchets_capacity_below_liquidity() public {
        // Maker M2 provides swap liquidity + capacity at basis price ~50.
        uint256 m2 = openMaker(perp, BOB, BOB, 200e6, 1e8, TICK_LOWER, TICK_UPPER);

        // Snapshot the maker's stored capacity at its add-time basis (~50).
        Capacity memory capBefore = makerDetails(perp, m2).capacity;
        uint128 liqBefore = makerDetails(perp, m2).liquidity;

        // A taker pushes the AMM price up (transient move). Takers never touch
        // maker.capacity, so M2's stored capacity still reflects the ~50 basis.
        openTaker(perp, ALICE, ALICE, 50e6, 0.1e6);
        (,, uint256 ammPriceAfterSwap,) = perp.poolState();
        assertGt(ammPriceAfterSwap, INITIAL_INDEX, "swap should move AMM up");

        // Remove half the liquidity, then re-add the identical half.
        vm.startPrank(BOB);
        perp.adjustMaker(
            AdjustMakerParams({posId: m2, marginDelta: 0, liquidityDelta: -5e7, amt0Limit: 0, amt1Limit: 0})
        );
        perp.adjustMaker(
            AdjustMakerParams({
                posId: m2,
                marginDelta: 0,
                liquidityDelta: 5e7,
                amt0Limit: type(uint256).max,
                amt1Limit: type(uint256).max
            })
        );
        vm.stopPrank();

        Capacity memory capAfter = makerDetails(perp, m2).capacity;
        uint128 liqAfter = makerDetails(perp, m2).liquidity;

        // V4 liquidity is fully restored...
        assertEq(liqAfter, liqBefore, "liquidity must be restored to original");
        // ...and stored capacity is restored EXACTLY: the debit/credit are inverse.
        // (On baseline this ratcheted strictly down — assertLt held; the fix flips
        // it to exact equality on both sides.)
        assertEq(capAfter.long, capBefore.long, "long capacity restored exactly after benign cycle");
        assertEq(capAfter.short, capBefore.short, "short capacity restored exactly after benign cycle");
    }

    /* ----------------------------------------------------------------------- */
    /* rd2-H-07 / rd3-H-06: OOR capacity keeps utilization valid but is not    */
    /* executable for the close/liquidation direction                          */
    /* ----------------------------------------------------------------------- */

    /// Build a book with an outstanding long backed by in-range executable depth,
    /// plus an out-of-range maker whose above-price liquidity used to manufacture
    /// "long capacity" that a price-decreasing close can never reach. Returns the
    /// taker id and the in-range maker id.
    ///
    /// Baseline: A's + B's cap.long both count, so A can later strip its in-range
    /// depth while B's OOR capacity keeps utilization "valid".
    /// Fixed (Mechanism D): B's above-price range yields ZERO close-executable
    /// long capacity, so the outstanding long is backed ONLY by A's reachable
    /// depth — and stripping that depth below oi.long is a utilization violation.
    function _buildLongBook() internal returns (uint256 takerId, uint256 makerA) {
        // In-range maker A (~40..60) provides the executable liquidity the taker
        // opens against and the depth a close must traverse.
        makerA = openMaker(perp, ALICE, ALICE, 1e12, 1e8, TICK_LOWER, TICK_UPPER);

        // Out-of-range maker B (~55..60) sits ABOVE the price. Under the fix it
        // contributes no close-executable long capacity (and no short capacity,
        // being above the band ceiling): a long-closing sell moves away from it.
        openMaker(perp, BOB, BOB, 1e12, 1e8, OOR_TICK_LOWER, OOR_TICK_UPPER);

        // Taker opens a long against A's in-range liquidity (AMM ~50 -> ~51).
        takerId = openTaker(perp, CAROL, CAROL, 10e6, 0.4e6);

        OpenInterest memory oi = perp.openInterest();
        assertGt(oi.long, 0, "expected outstanding long OI");
    }

    /// rd2-H-07 — Executable-depth capacity blocks the strip and guarantees the close fills
    ///
    /// Baseline: A strips almost all in-range depth to a dust sliver; B's
    /// above-range long capacity keeps checkUtilization passing, so the state is
    /// "utilization-valid" yet a full close (a price-decreasing sell) reverts
    /// InsufficientLiquidityToFill.
    ///
    /// Fixed: capacity counts only close-executable depth (B contributes 0), so
    /// the outstanding long is backed solely by A. The strip that would remove
    /// that depth from under the OI is now a utilization violation and reverts
    /// (LongUtilizationExceeded) — the utilization-valid-but-unfillable state is
    /// unreachable. Executable depth therefore remains, and the FULL close FILLS.
    /// (On baseline the strip does NOT revert, so this expect-revert fails there:
    /// the flip is verified both ways.)
    function test_rd2_H_07_full_close_fills_depth_protected() public {
        (uint256 takerId, uint256 makerA) = _buildLongBook();

        // The strip that used to leave only OOR capacity is rejected: it would
        // pull close-executable depth below the outstanding long OI.
        vm.prank(ALICE);
        vm.expectRevert(LongUtilizationExceeded.selector);
        perp.adjustMaker(
            AdjustMakerParams({posId: makerA, marginDelta: 0, liquidityDelta: -(1e8 - 1e4), amt0Limit: 0, amt1Limit: 0})
        );

        // Executable depth is intact, so the owner's full close (sell 0.4 perp
        // back) fills instead of reverting — the exit is guaranteed.
        vm.prank(CAROL);
        perp.adjustTaker(AdjustTakerParams({posId: takerId, marginDelta: 0, perpDelta: -0.4e6, amt1Limit: 0}));

        assertEq(perp.openInterest().long, 0, "long fully closed");
    }

    /// rd3-H-06 — Executable-depth capacity keeps an underwater long liquidatable
    ///
    /// Baseline: with in-range depth stripped and only above-range capacity left,
    /// a liquidation of an underwater long reverts InsufficientLiquidityToFill —
    /// the position stays open and badDebt is never realized (a solvency hole).
    ///
    /// Fixed: the strip that would freeze the liquidation is rejected
    /// (LongUtilizationExceeded), so A's reachable depth remains. Driven
    /// underwater by funding, the long is liquidatable AND the liquidating swap
    /// sources that depth: the liquidation executes and badDebt is realized
    /// (increases from 0). The PoC flips.
    function test_rd3_H_06_liquidation_executes_baddebt_realized() public {
        (uint256 takerId, uint256 makerA) = _buildLongBook();

        // Same protection as rd2-H-07: the depth-removing strip is rejected.
        vm.prank(ALICE);
        vm.expectRevert(LongUtilizationExceeded.selector);
        perp.adjustMaker(
            AdjustMakerParams({posId: makerA, marginDelta: 0, liquidityDelta: -(1e8 - 1e4), amt0Limit: 0, amt1Limit: 0})
        );

        // Arm a positive funding rate (EMA(amm) > EMA(index)) then let it accrue,
        // draining the long's margin so it becomes liquidatable.
        vm.warp(block.timestamp + 1 days);
        perp.touch();
        vm.warp(block.timestamp + 100 days);

        assertEq(perp.solvencyState().badDebt, 0, "no bad debt realized yet");

        // Liquidation passes the liquidatable check and sources A's reachable
        // close depth: it executes and realizes bad debt.
        perp.liquidateTaker(takerId, FEE_RECIPIENT, 0.4e6);

        assertGt(perp.solvencyState().badDebt, 0, "bad debt realized by executed liquidation");
        assertEq(perp.openInterest().long, 0, "underwater long closed");
    }

    /* ----------------------------------------------------------------------- */
    /* Non-reproduced members — targeted executable-depth unit assertions      */
    /* ----------------------------------------------------------------------- */

    /// rd3-M-06 — Remote low-price maker ranges earn no utilization rent
    ///
    /// A maker range sitting entirely BELOW the price-impact band floor is not
    /// reachable by any bounded closing swap, so under Mechanism D it contributes
    /// ZERO capacity — long or short. Zero stored capacity means zero utilization
    /// earnings basis, so such remote liquidity cannot capture rent while backing
    /// no executable exit.
    function test_rd3_M_06_remote_low_range_earns_no_rent() public {
        // In-range maker + taker so utilization fees are actually accruing.
        openMaker(perp, ALICE, ALICE, 1e12, 1e8, TICK_LOWER, TICK_UPPER);
        openTaker(perp, CAROL, CAROL, 10e6, 0.4e6);

        Capacity memory capBefore = perp.capacity();

        // Remote LOW maker: range around price ~20, far below the band floor
        // (~45 at index 50, deviation 10%). Ticks are multiples of TICK_SPACING.
        int24 remoteLower = 24960; // ~12
        int24 remoteUpper = 27690; // ~16
        uint256 remote = openMaker(perp, BOB, BOB, 1e12, 1e8, remoteLower, remoteUpper);

        // It adds no market capacity...
        Capacity memory capAfter = perp.capacity();
        assertEq(capAfter.long, capBefore.long, "remote-low range adds no long capacity");
        assertEq(capAfter.short, capBefore.short, "remote-low range adds no short capacity");

        // ...and its own stored capacity is zero, so its utilization-earnings
        // basis is zero: it earns no rent.
        Capacity memory remoteCap = makerDetails(perp, remote).capacity;
        assertEq(remoteCap.long, 0, "remote maker has zero long capacity");
        assertEq(remoteCap.short, 0, "remote maker has zero short capacity");

        // Accrue time so any util fees would have been credited; the remote
        // maker's earned utilization is still zero (capacity * earnings = 0).
        vm.warp(block.timestamp + 30 days);
        perp.touch();
        MakerTimeFees memory tf = _makerUtil(remote);
        assertEq(tf.longUtil, 0, "remote maker earns no long utilization rent");
        assertEq(tf.shortUtil, 0, "remote maker earns no short utilization rent");
    }

    /// rd2-I-16 — Terminal high tick offers no executable buy-side fill
    ///
    /// A maker range at the very top of the tick space sits above the band
    /// ceiling: a short-closing (price-INCREASING) buy cannot reach it, so it
    /// backs no short capacity — and being above the price it backs no long
    /// capacity either. Terminal liquidity that offers no executable fill in the
    /// needed direction is not counted.
    function test_rd2_I_16_terminal_high_range_no_buyside_capacity() public {
        openMaker(perp, ALICE, ALICE, 1e12, 1e8, TICK_LOWER, TICK_UPPER);
        Capacity memory capBefore = perp.capacity();

        // Range near the top of usable tick space, far above the band ceiling.
        int24 topLower = 138150; // very high price, far above the band ceiling
        int24 topUpper = 138180; // == MAX_TICK (terminal top of tick space)
        uint256 top = openMaker(perp, BOB, BOB, 1e12, 1e8, topLower, topUpper);

        Capacity memory capAfter = perp.capacity();
        assertEq(capAfter.short, capBefore.short, "terminal-high range adds no short (buy-side) capacity");
        assertEq(capAfter.long, capBefore.long, "terminal-high range adds no long capacity");

        Capacity memory topCap = makerDetails(perp, top).capacity;
        assertEq(topCap.long, 0, "terminal maker has zero long capacity");
        assertEq(topCap.short, 0, "terminal maker has zero short capacity");
    }

    /// rd3-I-12 — Bitmap-word exact-fill residual is accepted dust, authorizing no OI
    ///
    /// A maker left with only a dust sliver of in-range liquidity yields a
    /// correspondingly dust capacity; the market capacity equals exactly that
    /// sliver (no phantom capacity is manufactured by bitmap-word segmentation).
    /// The residual is accepted as dust: an open that tries to source more than
    /// the sliver can executably fill is rejected — the un-fillable sliver never
    /// backs OI. With capacity now equal to the executable band depth, that
    /// rejection surfaces as the band/executability guard (PriceImpactTooHigh):
    /// the swap cannot fill the requested size within the reachable band.
    function test_rd3_I_12_dust_sliver_authorizes_no_oi() public {
        // A maker with a tiny sliver of liquidity: capacity is dust.
        uint256 sliver = openMaker(perp, ALICE, ALICE, 1e12, 1e4, TICK_LOWER, TICK_UPPER);
        Capacity memory cap = perp.capacity();

        // The sliver's close-executable long capacity is well below one perp unit,
        // and it is the SOLE capacity source — no bitmap phantom capacity.
        assertLt(cap.long, uint128(0.001e6), "dust sliver yields only dust long capacity");
        assertEq(makerDetails(perp, sliver).capacity.long, cap.long, "sliver is the sole capacity source");

        // An open that tries to take more than the sliver can executably fill is
        // rejected: no OI is authorized against the un-fillable residual.
        uint128 margin = 10e6;
        deal(USDC, BOB, margin);
        vm.startPrank(BOB);
        SafeTransferLib.safeApprove(USDC, address(perp), margin);
        vm.expectRevert(PriceImpactTooHigh.selector);
        perp.openTaker(OpenTakerParams({holder: BOB, margin: margin, perpDelta: int256(uint256(cap.long) + 1), amt1Limit: 0}));
        vm.stopPrank();

        // And OI never got authorized against the sliver.
        assertEq(perp.openInterest().long, 0, "no OI authorized against the un-fillable sliver");
    }

    /// @dev Recompute a maker's accrued utilization earnings at the current cumulatives, without mutating state.
    function _makerUtil(uint256 posId) internal view returns (MakerTimeFees memory tf) {
        Maker memory m = makerDetails(perp, posId);
        Cumulatives memory c = perp.cumulatives();
        tf.longUtil = uint256(m.capacity.long) * (c.longUtilEarningsX96 - m.lastLongUtilEarningsX96) / Q96;
        tf.shortUtil = uint256(m.capacity.short) * (c.shortUtilEarningsX96 - m.lastShortUtilEarningsX96) / Q96;
    }
}
