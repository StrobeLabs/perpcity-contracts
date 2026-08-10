// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../../test/Base.sol";
import {Perp} from "../../../src/Perp.sol";
import {USDC, MIN_OPENING_MARGIN} from "../../../src/libraries/Constants.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "../../../src/libraries/Structs.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";

/// Reproduction harness for the "unmapped" execution region.
///
/// rd1-H-10: Perp Markets Accept Stale Beacon Prices
contract Repro_Unmapped is Base {
    Perp internal perp;
    IBeacon internal beacon;

    function setUp() public override {
        super.setUp();
        (beacon, perp,) = deployBeaconAndPerp();
    }

    /// rd1-H-10: Perp Markets Accept Stale Beacon Prices
    ///
    /// `PerpLogic.accrue()` reads `snap.spots.index = uint128(env.modules.beacon.index())`
    /// with no freshness enforcement. `IBeacon` exposes no staleness metadata and the
    /// `IdentityBeacon` implementation keeps returning the last stored index until another
    /// update is submitted. If the off-chain signer/verifier/relayer pipeline stalls, the
    /// perp keeps mark price, funding, price-impact bounds, margin health and liquidations
    /// running against an arbitrarily old index. This PoC shows the market continuing to
    /// accept trades against a 30-day-stale index with no revert.
    function test_rd1_H_10_stale_beacon_prices() public {
        // Market bootstrapped while the beacon index is fresh.
        uint256 bootstrapIndex = beacon.index();
        assertEq(bootstrapIndex, INITIAL_INDEX, "sanity: fresh index at bootstrap");

        // Provide maker liquidity while the price feed is live.
        openMaker(perp);

        // Simulate a total off-chain beacon outage (signer/verifier/relayer down, or an
        // intentional DDoS of that pipeline): NO beacon.update() for 30 days.
        skip(30 days);

        // The beacon has no freshness metadata and simply returns the last stored index
        // forever. The price is now 30 days stale, yet indistinguishable from a fresh one.
        assertEq(beacon.index(), bootstrapIndex, "beacon returns last stored index indefinitely");

        // accrue() consumes that stale index with no staleness guard, so the perp still
        // accepts a brand-new trade against the 30-day-old price. If freshness were
        // enforced this open would revert; at baseline it succeeds.
        uint256 posId = openTaker(perp, OPEN_TAKER_CALLER, TAKER_HOLDER, TAKER_MARGIN, TAKER_LONG_PERP_DELTA);

        Position memory pos = position(perp, posId);
        assertGt(pos.margin, 0, "taker opened -> market operated on a 30-day-stale index");
        assertEq(pos.delta.amount0(), int128(TAKER_LONG_PERP_DELTA), "trade filled against stale price");

        // Routine accrual (touch) likewise never reverts on staleness, and the index
        // consumed remains the frozen bootstrap value.
        perp.touch();
        assertEq(beacon.index(), bootstrapIndex, "still stale, still silently accepted");
    }
}
