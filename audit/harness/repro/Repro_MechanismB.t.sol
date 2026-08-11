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
import {IMarginRatios} from "../../../src/interfaces/modules/IMarginRatios.sol";
import {IPricing} from "../../../src/interfaces/modules/IPricing.sol";
import {IFunding} from "../../../src/interfaces/modules/IFunding.sol";
import {IFees} from "../../../src/interfaces/modules/IFees.sol";
import {IPriceImpact} from "../../../src/interfaces/modules/IPriceImpact.sol";
import {console2} from "forge-std/console2.sol";

/// @dev A dynamic, skew-aware taker margin-ratios module. Its live tiers rise once a `raise()` toggle is
///      flipped (standing in for the module reacting to crowded long open interest). Maker tiers are static.
///      This is the "dynamic IMarginRatios module" that finding rd2-L-07 requires: the Perp must re-read it
///      LIVE at each risk gate, because a taker opened under the low tier is judged against the current tier.
contract DynamicMarginRatios is IMarginRatios {
    bool public raised;

    function raise() external {
        raised = true;
    }

    function takerMarginRatios() external view returns (uint24 init, uint24 liq, uint24 backstop) {
        if (raised) return (0.20e6, 0.18e6, 0.10e6); // crowded-OI regime: 20% / 18% / 10%
        return (0.10e6, 0.05e6, 0.02e6); // base regime: 10% / 5% / 2%
    }

    function makerMarginRatios() external pure returns (uint24, uint24, uint24) {
        return (1e6, 0.9e6, 0.8e6);
    }
}

/// @title Repro_MechanismB
/// @notice Inverse/positive PoCs for the "direction-aware margin gate" (Mechanism B). Unlike the bug-present
///         repros, these are written to PASS iff the FIX is in place: each asserts behaviour the baseline
///         wrongly blocks (rd3-M-22: gradual delevering of an unhealthy-but-solvent position) or wrongly
///         permits to escape (rd2-L-07: liquidation judged against a stale, too-low risk tier).
///
/// @dev Shared frozen-EMA fact (see Repro_Positions): every action in a single block leaves the EMAs at their
///      constructor value, so the mock mark collapses to (ammPrice + index) / 2, letting each test recompute
///      the exact health ratio the contract used.
contract Repro_MechanismB is Base {
    Perp internal perp;
    IBeacon internal beacon;

    uint256 internal constant INIT_MR = 0.1e6; // taker initial margin ratio (10%)
    uint256 internal constant LIQ_MR = 0.05e6; // taker liquidation margin ratio (5%)

    function setUp() public override {
        super.setUp();
        (beacon, perp,) = deployBeaconAndPerp();
    }

    /// @dev Recomputes the taker health ratio (scaled by 1e6) exactly as PerpLogic.isHealthy() does,
    ///      valuing the position at mark = (ammPrice + `index`) / 2 (the frozen-EMA fair price).
    function _takerHealthBps(uint256 posId, uint256 index) internal view returns (uint256) {
        Position memory pos = perp.positions(posId);
        (,, uint256 ammPrice,) = perp.poolState();
        uint256 mark = (ammPrice + index) / 2;

        int256 a0 = int256(pos.delta.amount0());
        int256 a1 = int256(pos.delta.amount1());
        int256 perpVal = a0 * int256(mark) / int256(Q96);
        uint256 posVal = perpVal >= 0 ? uint256(perpVal) : uint256(-perpVal);
        int256 equity = int256(uint256(pos.margin)) + perpVal + a1;

        if (equity <= 0) return 0;
        return uint256(equity) * 1e6 / (posVal + 1);
    }

    function _openDeepMaker() internal {
        address maker = makeAddr("deepMaker");
        openMaker(perp, maker, maker, 100_000e6, 1.5e9, int24(36870), int24(40950));
    }

    /* ---------------------------------------------------------------------------------------------- */
    /* rd3-M-22: Exposure-reducing adjustments must not be blocked by the absolute band               */
    /* ---------------------------------------------------------------------------------------------- */

    /// rd3-M-22 — adjustTaker blocks gradual delevering of an unhealthy-but-solvent position.
    ///
    /// At baseline adjustTaker gates every post-adjust state at the absolute liquidation ratio, so a position
    /// that has fallen below the liquidation tier (but is still solvent) cannot reduce its own exposure: the
    /// partial close still lands below the band and reverts MarginRatioTooLow, even though it strictly reduces
    /// risk. The direction-aware gate instead requires only that a risk-reducing edit not WORSEN health, so
    /// the holder can deleverage toward safety.
    ///
    /// Inverse flip: this delever SUCCEEDS after the fix but REVERTS (MarginRatioTooLow) at baseline.
    function test_rd3_M_22_delever_below_liq_succeeds() public {
        _openDeepMaker();

        address holder = makeAddr("m22_holder");
        // Open a 3.0 perp long backed by 18 USDC (~12% at the fair price, above the 10% initial tier).
        uint256 posId = openTaker(perp, holder, holder, 18e6, int256(3.0e6));
        assertGe(_takerHealthBps(posId, INITIAL_INDEX), INIT_MR, "opened above init margin");

        // A hard downward index move drops the mark so the long falls below the 5% liquidation tier while
        // remaining solvent (equity > 0). Same block => EMAs frozen => mark = (ammPrice + movedIndex) / 2.
        uint256 movedIndex = 41 * Q96;
        vm.mockCall(address(beacon), abi.encodeWithSelector(IBeacon.index.selector), abi.encode(movedIndex));

        uint256 healthBefore = _takerHealthBps(posId, movedIndex);
        assertGt(healthBefore, 0, "still solvent");
        assertLt(healthBefore, LIQ_MR, "sits below the liquidation tier (absolute band would block any adjust)");

        int128 sizeBefore = perp.positions(posId).delta.amount0();

        // Reduce exposure by selling 0.3 perp with no margin change: strictly risk-reducing.
        vm.prank(holder);
        perp.adjustTaker(AdjustTakerParams({posId: posId, marginDelta: 0, perpDelta: -0.3e6, amt1Limit: 1}));

        int128 sizeAfter = perp.positions(posId).delta.amount0();
        assertLt(uint256(int256(sizeAfter)), uint256(int256(sizeBefore)), "exposure reduced");
        assertEq(sizeAfter, int128(2.7e6), "delevered to 2.7 perp");

        // The delever improved health but the position is still below the liquidation tier: proof this is a
        // genuine sub-liquidation delever that the baseline absolute band rejects.
        uint256 healthAfter = _takerHealthBps(posId, movedIndex);
        assertGe(healthAfter, healthBefore, "health did not worsen");
        assertLt(healthAfter, LIQ_MR, "still below liq tier (baseline would have reverted this adjust)");
    }

    /* ---------------------------------------------------------------------------------------------- */
    /* rd2-L-07: Liquidation must use the live risk tier, not the open-time snapshot                  */
    /* ---------------------------------------------------------------------------------------------- */

    /// rd2-L-07 — Stale taker margin snapshots let a position escape liquidation under a dynamic module.
    ///
    /// A taker opens under a dynamic module's low tier (5% liq). The module then rises to a 18% liq tier
    /// (crowded-OI regime). The position now sits below the LIVE liquidation tier but above the snapshot
    /// stored at open. At baseline liquidateTaker checks the stale `pos.liqMarginRatio` (5%) and reverts
    /// NotLiquidatable; the fix reads the tier live from the module, so the position is liquidatable.
    ///
    /// Inverse flip: the full liquidation SUCCEEDS after the fix but REVERTS (NotLiquidatable) at baseline.
    function test_rd2_L_07_liquidation_uses_live_tier() public {
        DynamicMarginRatios dyn = new DynamicMarginRatios();
        (beacon, perp,) = deployBeaconAndPerp(
            IPricing(address(pricing)),
            IFunding(address(funding)),
            IFees(address(fees)),
            IMarginRatios(address(dyn)),
            IPriceImpact(address(priceImpact))
        );

        _openDeepMaker();

        // Victim opens under the LOW tier: a 3.0 perp long backed by 18 USDC (~12%, above the 10% init tier).
        address victim = makeAddr("l07_victim");
        uint256 posId = openTaker(perp, victim, victim, 18e6, int256(3.0e6));
        uint256 health = _takerHealthBps(posId, INITIAL_INDEX);
        assertGe(health, INIT_MR, "opened above the base (low-tier) init margin");

        // Snapshot stored at open reflects the low tier.
        assertEq(perp.positions(posId).liqMarginRatio, uint24(LIQ_MR), "snapshot is the low 5% liq tier");

        // The dynamic module rises to the crowded-OI regime (18% liq). Health is unchanged (~12%): it now sits
        // below the LIVE 18% liq tier but above the stale 5% snapshot.
        dyn.raise();
        assertLt(health, uint256(0.18e6), "below the live liquidation tier");
        assertGe(health, LIQ_MR, "above the stale snapshot tier");

        // Full liquidation. Baseline uses the stale 5% snapshot -> NotLiquidatable; the fix reads 18% live.
        address liquidator = makeAddr("l07_liquidator");
        vm.prank(liquidator);
        perp.liquidateTaker(posId, liquidator, uint128(3.0e6));

        Position memory closed = perp.positions(posId);
        assertEq(closed.delta.amount0(), int128(0), "position fully liquidated under the live tier");
    }
}
