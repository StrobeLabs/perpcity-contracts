// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../../test/Base.sol";
import {Perp} from "../../../src/Perp.sol";
import {USDC, MIN_OPENING_MARGIN} from "../../../src/libraries/Constants.sol";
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
    /// adjustMaker() debits capacity by prorating the maker's *stored* capacity
    /// (basis = the AMM price when the liquidity was added) but re-credits by
    /// freshly calling calcCapacity() at the *current* AMM price. After a price
    /// move these are not inverse: a benign remove+re-add of the same liquidity
    /// ratchets stored capacity below what the (unchanged) pool liquidity
    /// supports. This test performs exactly one such cycle and shows the stored
    /// long capacity strictly drops even though V4 liquidity is fully restored.
    function test_rd2_H_04_removeReadd_ratchets_capacity_below_liquidity() public {
        // Maker M2 provides swap liquidity + capacity at basis price ~50.
        uint256 m2 = openMaker(perp, BOB, BOB, 200e6, 1e8, TICK_LOWER, TICK_UPPER);

        // Snapshot the maker's stored capacity at its add-time basis (~50).
        Capacity memory capBefore = makerDetails(perp, m2).capacity;
        uint128 liqBefore = makerDetails(perp, m2).liquidity;

        // A taker pushes the AMM price up (transient move). Takers never touch
        // maker.capacity, so M2's stored capacity still reflects the ~50 basis.
        openTaker(perp, ALICE, ALICE, 50e6, 0.4e6);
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
        // ...yet stored long capacity has been ratcheted strictly below its
        // pre-cycle value: the debit/credit are not inverse (the bug).
        assertLt(capAfter.long, capBefore.long, "stored capacity under-counted after benign cycle");
    }

    /* ----------------------------------------------------------------------- */
    /* rd2-H-07 / rd3-H-06: OOR capacity keeps utilization valid but is not    */
    /* executable for the close/liquidation direction                          */
    /* ----------------------------------------------------------------------- */

    /// Build a book where a long taker is outstanding but the only remaining
    /// maker capacity is out-of-range *above* the current price (long-side), so
    /// closing/liquidating the long (which must sell, pushing price DOWN) has no
    /// executable liquidity to traverse to. Returns the taker position id.
    function _buildStrippedLongBook() internal returns (uint256 takerId) {
        // In-range maker A (~40..60) provides the executable liquidity the taker
        // opens against.
        uint256 makerA = openMaker(perp, ALICE, ALICE, 1e12, 1e8, TICK_LOWER, TICK_UPPER);

        // Out-of-range maker B (~55..60) provides pure long-side capacity that
        // sits ABOVE the price. It counts toward cap.long but cannot be reached
        // by a price-decreasing (long-closing) swap.
        openMaker(perp, BOB, BOB, 1e12, 1e8, OOR_TICK_LOWER, OOR_TICK_UPPER);

        // Taker opens a long against A's in-range liquidity (AMM ~50 -> ~51).
        takerId = openTaker(perp, CAROL, CAROL, 10e6, 0.4e6);

        // Maker A strips almost all of its in-range liquidity, leaving a dust
        // sliver (still a maker, so no maker->taker conversion). checkUtilization
        // still passes because B's out-of-range long capacity covers oi.long.
        vm.prank(ALICE);
        perp.adjustMaker(
            AdjustMakerParams({
                posId: makerA,
                marginDelta: 0,
                liquidityDelta: -(1e8 - 1e4),
                amt0Limit: 0,
                amt1Limit: 0
            })
        );

        // Sanity: the state is still "utilization-valid" (oi.long <= cap.long),
        // which is precisely why the strip was permitted.
        OpenInterest memory oi = perp.openInterest();
        Capacity memory cap = perp.capacity();
        assertGt(oi.long, 0, "expected outstanding long OI");
        assertLe(oi.long, cap.long, "utilization must remain valid after strip");
    }

    /// rd2-H-07 — Stripping in-range liquidity while OOR capacity remains freezes exits
    ///
    /// With in-range depth stripped and only above-range long capacity left, a
    /// voluntary FULL close of the outstanding long (a price-decreasing sell)
    /// cannot be filled and reverts with InsufficientLiquidityToFill — even
    /// though the position is fully within reported capacity.
    function test_rd2_H_07_full_close_reverts_while_utilization_valid() public {
        uint256 takerId = _buildStrippedLongBook();

        // Owner attempts to fully close the long: sell 0.4 perp back. There is
        // no executable liquidity below the current price, so the all-or-nothing
        // swap reverts despite the position being "utilization-valid".
        vm.prank(CAROL);
        vm.expectRevert(InsufficientLiquidityToFill.selector);
        perp.adjustTaker(
            AdjustTakerParams({posId: takerId, marginDelta: 0, perpDelta: -0.4e6, amt1Limit: 0})
        );
    }

    /// rd3-H-06 — Reported capacity does not guarantee executable close liquidity
    ///
    /// Same stripped book, but now the long is driven underwater via funding and
    /// a keeper attempts liquidation. Because closing the long moves the AMM
    /// price DOWN — away from the above-range capacity that keeps utilization
    /// valid — the liquidating swap reverts with InsufficientLiquidityToFill.
    /// The liquidation is frozen and the bad debt cannot be realized: badDebt
    /// stays 0 while the underwater position remains open.
    function test_rd3_H_06_liquidation_frozen_baddebt_unrealized() public {
        uint256 takerId = _buildStrippedLongBook();

        // Arm a positive funding rate (EMA(amm) > EMA(index)) then let it accrue,
        // draining the long's margin so it becomes liquidatable.
        vm.warp(block.timestamp + 1 days);
        perp.touch();
        vm.warp(block.timestamp + 100 days);

        // Bad debt has not been realized while liquidation is (about to be) blocked.
        assertEq(perp.solvencyState().badDebt, 0, "no bad debt realized while blocked");

        // Liquidation passes the liquidatable check but then cannot source
        // executable close liquidity: the price-decreasing swap reverts.
        vm.expectRevert(InsufficientLiquidityToFill.selector);
        perp.liquidateTaker(takerId, FEE_RECIPIENT, 0.4e6);

        // The underwater long is still open and its bad debt still unrealized.
        assertEq(perp.solvencyState().badDebt, 0, "bad debt remains unrealized (liquidation frozen)");
        assertGt(perp.openInterest().long, 0, "underwater long OI remains open");
    }
}
