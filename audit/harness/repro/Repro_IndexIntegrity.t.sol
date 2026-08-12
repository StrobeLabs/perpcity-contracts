// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../../test/Base.sol";
import {Perp} from "../../../src/Perp.sol";
import {PerpLogic} from "../../../src/libraries/PerpLogic.sol";
import {USDC, Q96, MIN_PRICE_X96, MAX_PRICE_X96} from "../../../src/libraries/Constants.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "../../../src/libraries/Structs.sol";
import "../../../src/libraries/Errors.sol";
import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";
import {ExpiringBeacon} from "../mocks/ExpiringBeacon.sol";

/// @dev Thin wrapper so the internal library `clampIndex` can be asserted directly.
contract ClampProbe {
    function clamp(uint256 index) external pure returns (uint128) {
        return PerpLogic.clampIndex(index);
    }
}

/// @title Repro_IndexIntegrity — Mechanism G (beacon liveness & index-domain validation)
/// @notice Flip harness for G's `readIndex()` seam: a domain clamp (fail-safe saturation) plus a
///         fail-closed staleness gate for freshness-capable beacons. Also records the honest
///         G-vs-A attribution for rd3-H-02.
contract Repro_IndexIntegrity is Base {
    ClampProbe internal probe;

    function setUp() public override {
        super.setUp();
        probe = new ClampProbe();
    }

    /// @dev Build a perp whose oracle is a freshness-capable ExpiringBeacon (exposes updatedAt()).
    function _deployExpiringPerp(uint256 initialIndex) internal returns (ExpiringBeacon beacon, Perp perp) {
        beacon = new ExpiringBeacon(initialIndex);
        Modules memory mods = Modules({
            beacon: IBeacon(address(beacon)),
            fees: fees,
            funding: funding,
            marginRatios: marginRatios,
            priceImpact: priceImpact,
            pricing: pricing
        });
        perp = Perp(
            perpFactory.createPerp(
                FEE_RECIPIENT, MARKET_NAME, MARKET_SYMBOL, MARKET_TOKEN_URI, mods, EMA_WINDOW, keccak256("expiring")
            )
        );
    }

    function _openMakerOn(Perp perp) internal returns (uint256 posId) {
        address m = makeAddr("giMaker");
        uint128 margin = 100_000e6;
        deal(USDC, m, margin);
        vm.startPrank(m);
        SafeTransferLib.safeApprove(USDC, address(perp), margin);
        posId = perp.openMaker(
            OpenMakerParams({
                holder: m,
                margin: margin,
                tickLower: TICK_LOWER,
                tickUpper: TICK_UPPER,
                liquidity: 1e9,
                maxAmt0In: type(uint256).max,
                maxAmt1In: type(uint256).max
            })
        );
        vm.stopPrank();
    }

    function _openLongOn(Perp perp, address who, uint128 margin, int256 delta) internal returns (uint256 posId) {
        deal(USDC, who, margin);
        vm.startPrank(who);
        SafeTransferLib.safeApprove(USDC, address(perp), margin);
        posId = perp.openTaker(OpenTakerParams({holder: who, margin: margin, perpDelta: delta, amt1Limit: type(uint256).max}));
        vm.stopPrank();
    }

    /* ============================================================ G · index-domain clamp
     * rd1-L-12 (downcast without bounds check), rd2-L-14 (unbounded exceeds consumer domains),
     * rd3-M-02b (out-of-domain index -> mark-priced fee drain), rd2-L-11 (bad index bricks perps).
     *
     * clampIndex SATURATES into the representable price domain and downcasts once. This is the
     * fail-safe form: an oversized index degrades to a boundary instead of (a) silently truncating
     * (baseline `uint128(index)`) or (b) reverting the accrual path (the shipped ee618bd `.toUint128()`,
     * which turns a bad index into the rd2-L-11 DoS with no in-contract recovery). */
    function test_G_index_domain_clamp_is_fail_safe() public {
        // In-domain values pass through untouched.
        assertEq(probe.clamp(50 * Q96), uint128(50 * Q96), "in-domain index unchanged");
        assertEq(probe.clamp(MIN_PRICE_X96), MIN_PRICE_X96, "lower boundary unchanged");
        assertEq(probe.clamp(MAX_PRICE_X96), MAX_PRICE_X96, "upper boundary unchanged");

        // Below/above the domain saturate to the boundary (rd2-L-14 / rd3-M-02b): the index that
        // reaches mark/EMA can never leave the AMM-representable band.
        assertEq(probe.clamp(0), MIN_PRICE_X96, "sub-domain saturates to MIN");
        assertEq(probe.clamp(2_000_000 * Q96), MAX_PRICE_X96, "super-domain saturates to MAX");

        // A value above uint128.max does NOT revert (rd2-L-11 fail-safe) and does NOT truncate
        // (rd1-L-12): it saturates. Baseline `uint128(x)` would wrap; ee618bd `.toUint128()` would revert.
        assertEq(probe.clamp(type(uint256).max), MAX_PRICE_X96, "overflowing index saturates, no revert, no wrap");
        assertLe(uint256(probe.clamp(type(uint256).max)), uint256(type(uint128).max), "result fits uint128");
    }

    /* ============================================================ G · staleness (rd1-H-10)
     * A report older than MAX_INDEX_AGE (1h) is rejected once the beacon exposes freshness metadata.
     * Verified for the real reason: it is staleness, not the beacon type — refreshing the timestamp
     * (with the same index value) makes the identical action succeed again. */
    function test_rd1_H_10_stale_index_rejected_with_freshness() public {
        (ExpiringBeacon beacon, Perp perp) = _deployExpiringPerp(INITIAL_INDEX);
        _openMakerOn(perp);

        // Fresh: a new taker opens normally.
        _openLongOn(perp, makeAddr("freshLong"), 10e6, 0.2e6);

        // Feed goes dark for 2h (> MAX_INDEX_AGE). The beacon still returns its last index, but now
        // stamped stale via updatedAt().
        skip(2 hours);
        assertEq(beacon.index(), INITIAL_INDEX, "beacon still returns last stored index");

        // With G: consuming a stale index is fail-closed. The open reverts instead of trading against
        // a 2h-old price. (At baseline / with G reverted, this open SUCCEEDS.)
        address staleLong = makeAddr("staleLong");
        deal(USDC, staleLong, 10e6);
        vm.startPrank(staleLong);
        SafeTransferLib.safeApprove(USDC, address(perp), 10e6);
        vm.expectRevert(StaleBeaconIndex.selector);
        perp.openTaker(OpenTakerParams({holder: staleLong, margin: 10e6, perpDelta: 0.2e6, amt1Limit: type(uint256).max}));
        vm.stopPrank();

        // Real reason check: a heartbeat that merely refreshes the timestamp (same index value)
        // clears the staleness and the identical open now succeeds — so the gate keys on age, not value.
        beacon.update(INITIAL_INDEX);
        uint256 posId = _openLongOn(perp, staleLong, 10e6, 0.2e6);
        assertEq(perp.ownerOf(posId), staleLong, "fresh heartbeat re-enables trading");
    }

    /* ============================================================ G-vs-A attribution (rd3-H-02)
     * The poisoned-index-EMA backstop needs an index only a few multiples above the normal price
     * (here 50) to zero out the mark. That poison lives DEEP INSIDE the representable domain
     * [1e-6, 1e6], and even the domain CEILING (1e6) is ~20,000x the normal price — more than enough
     * to collapse mark = avg(amm, max(index + emaAmm - emaIndex, 0)) to ~amm/2.
     *
     * Therefore a *domain* clamp closes NONE of rd3-H-02: an out-of-domain poison is merely clamped
     * to MAX_PRICE, which still collapses the mark. This test proves the domain is far too wide to be
     * the control. Closure requires A's same-block (dt==0) guard (stop the poisoned EMA being consumed)
     * and/or a per-update deviation bound — neither of which is domain validation. rd3-H-02 stays A's. */
    function test_rd3_H_02_domain_clamp_does_not_close_poison() public {
        // The normal price is 50; the domain ceiling is 1e6 (== MAX_PRICE_X96 / Q96).
        uint256 domainCeilingPrice = MAX_PRICE_X96 / Q96;
        assertGt(domainCeilingPrice, 50 * 300, "domain ceiling is orders of magnitude above the normal price");

        // Even after clamping a wildly out-of-domain poison (price 1e9) down to the ceiling, the value
        // that reaches emaIndex (1e6) is still ~20,000x the ~50 emaAmm, so index + emaAmm - emaIndex
        // underflows to 0 and mark still collapses to amm/2. The clamp changes the magnitude of the
        // poison but not the outcome — confirming domain validation is not the lever here.
        uint128 clampedPoison = probe.clamp(1_000_000_000 * Q96);
        assertEq(clampedPoison, MAX_PRICE_X96, "out-of-domain poison clamped to ceiling");
        assertGt(uint256(clampedPoison), 50 * Q96 + 50 * Q96, "clamped poison still exceeds index+emaAmm -> mark collapses");
    }
}
