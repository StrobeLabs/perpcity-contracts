// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../../test/Base.sol";
import {Perp} from "../../../src/Perp.sol";
import {USDC, Q96, E6, WAD} from "../../../src/libraries/Constants.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";
import {IPricing} from "../../../src/interfaces/modules/IPricing.sol";
import {IFunding} from "../../../src/interfaces/modules/IFunding.sol";
import {IFees} from "../../../src/interfaces/modules/IFees.sol";
import {IMarginRatios} from "../../../src/interfaces/modules/IMarginRatios.sol";
import {IPriceImpact} from "../../../src/interfaces/modules/IPriceImpact.sol";
import {Pricing} from "../../../test/mocks/Pricing.sol";
import {PriceImpact} from "../../../test/mocks/PriceImpact.sol";
import {console2} from "forge-std/console2.sol";
import {Vm} from "forge-std/Vm.sol";
import "../../../src/libraries/Structs.sol";
import "../../../src/libraries/Errors.sol";

/// @title Repro_PremiumDeltaDependency
/// @notice DEDICATED VERIFICATION PoC (not a bug repro, not a fix) for emergent finding #3 — the
///         `maxPremiumRatio` vs `delta` dependency of Mechanism A's executable-price eligibility
///         (A_Y.md "Change 3" / lessons.md Part-1 #3). Runs under `FOUNDRY_PROFILE=adversarial`.
///
/// Mechanism A wires two INDEPENDENT owner-set knobs:
///   - `maxPremiumRatio` on the `Pricing` mock  -> the mark's premium cap.
///       mark = index + clamp(emaAmm - emaIndex, +/- index*maxPremiumRatio)
///   - `delta` on the `PriceImpact` mock         -> the price-impact band half-width.
///       the settled AMM (and its EMA) can sit at most `delta` below the index.
///
/// A's Change 3 keys liquidation/backstop eligibility on the WORSE OF the index-anchored mark and the
/// settled executable close price (the AMM EMA). This PoC proves Change 3 does INDEPENDENT work *only*
/// when `maxPremiumRatio < delta`:
///
///   - `maxPremiumRatio >= delta` (10%/10%): the band caps the settled discount at `delta <= ratio`, so
///     the premium clamp never binds and the mark EQUALS the settled executable price. Mark-only and
///     worse-of eligibility read the same price and never disagree -> Change 3 is INERT (redundant with
///     Mechanism Y + the mark). No funds are ever at risk in this regime.
///
///   - `maxPremiumRatio <  delta` (3%/10%): at the band floor the AMM/EMA sit `delta` below the index but
///     the mark clamps only `ratio` below it, so the mark stays materially ABOVE the executable price.
///     Mark-only eligibility reports HEALTHY while worse-of reports LIQUIDATABLE -> Change 3 is
///     LOAD-BEARING (this is the mechanism behind rd3-H-09).
///
/// The finding is a governance FOOTGUN (severity Low-Medium): setting the knobs equal makes an operator
/// believe Change 3 protects them when Y + the mark actually do; a mis-tuning (`ratio < delta`) opens the
/// gap Change 3 is there to catch. "Inert" means redundant, not absent.
///
/// Shared harness scale: `INITIAL_INDEX = 50 * Q96`; the beacon index is held constant, so `emaIndex`
/// stays EXACTLY equal to the index and the mark reduces to `index + clamp(emaAmm - index, +/-index*ratio)`.
contract Repro_PremiumDeltaDependency is Base {
    using FixedPointMathLib for *;
    using SafeCastLib for *;

    uint256 internal constant RATIO_EQ = 0.10e18; // maxPremiumRatio in the `>= delta` regime
    uint256 internal constant RATIO_LT = 0.03e18; // maxPremiumRatio in the `<  delta` regime
    uint256 internal constant DELTA = 0.10e18; // band half-width, identical in BOTH regimes

    address internal victim = makeAddr("pdd_victim");
    address internal liqRec = makeAddr("pdd_liqRec");
    address internal pusher = makeAddr("pdd_pusher");

    struct Probe {
        Perp perp;
        uint256 vPos;
        uint24 liqMr;
        uint256 index; // beacon index (held constant)
        uint256 emaAmm; // settled AMM EMA == the executable close price eligibility keys on
        uint256 emaIndex; // settled index EMA (== index exactly, index held constant)
        uint256 mark; // index-anchored, bounded-premium mark the contract would use
        int256 healthAtMark; // ppm, mark-only health
        int256 healthAtExec; // ppm, executable-price health
        bool markOnlyLiquidatable; // Change 3 OFF: eligibility on the mark alone
        bool worseOfLiquidatable; // Change 3 ON (as-is): eligibility on worse(mark, exec)
    }

    /* ------------------------------------------------------------------ probe */

    /// @dev Build a market at (`ratio`, `delta`), open the SAME long, drive the AMM down to `targetPrice`
    ///      WITHIN the band and settle the EMA there, then read the exact mark/exec the contract's next
    ///      (same-block, dt==0) accrue would use and compute BOTH eligibility verdicts from those same
    ///      on-chain values. Leaves the market in the same block as the final touch so a caller may
    ///      immediately liquidate against the settled EMA (the same-block guard keeps that EMA).
    function _probe(uint256 ratio, uint256 delta, uint256 targetPrice) internal returns (Probe memory pr) {
        Pricing pricing_ = new Pricing(ratio);
        PriceImpact pi_ = new PriceImpact(delta);
        (, Perp p,) = deployBeaconAndPerp(
            IPricing(address(pricing_)),
            IFunding(address(funding)),
            IFees(address(fees)),
            IMarginRatios(address(marginRatios)),
            IPriceImpact(address(pi_))
        );
        pr.perp = p;

        // Deep wide maker (long+short capacity spanning the band) + deep low maker (short capacity toward
        // the band floor). Identical in both regimes.
        openMaker(p, makeAddr("pdd_dw_o"), makeAddr("pdd_dw_h"), 100_000e6, 1.5e9, 36870, 40950);
        openMaker(p, makeAddr("pdd_dm_o"), makeAddr("pdd_dm_h"), 150e6, 50000000, 33000, 36870);

        // The SAME moderately-levered long in both regimes: healthy at the clamped mark, under water at the
        // executable close price.
        pr.vPos = openTaker(p, victim, victim, 14e6, 2.0e6);
        pr.liqMr = position(p, pr.vPos).liqMarginRatio;

        // Walk the AMM down within the band, then settle the AMM-EMA there across blocks (a same-block-only
        // push would be, correctly, ignored by the part-2 same-block guard).
        _pushDownTo(p, targetPrice);
        for (uint256 i = 0; i < 10; i++) {
            p.touch();
            skip(15 minutes);
            p.touch();
        }

        // Read the settled EMA the next same-block accrue retains and eligibility keys on.
        vm.recordLogs();
        p.touch(); // dt==0 vs the loop's last touch: EMA is retained; still emits the refresh event
        (pr.emaAmm, pr.emaIndex) = _readEmas();

        pr.index = INITIAL_INDEX;
        pr.mark = pricing_.fairPrice(0, pr.index, pr.emaAmm, pr.emaIndex);

        (pr.healthAtMark,) = _healthAtOn(p, pr.vPos, pr.mark);
        (pr.healthAtExec,) = _healthAtOn(p, pr.vPos, pr.emaAmm);

        int256 liq = int256(uint256(pr.liqMr));
        pr.markOnlyLiquidatable = pr.healthAtMark < liq;
        pr.worseOfLiquidatable = pr.healthAtMark < liq || pr.healthAtExec < liq;
    }

    /* ============================================================ 1. price relationship + inertness */

    /// maxPremiumRatio (10%) >= delta (10%): at the band floor the mark EQUALS the settled executable
    /// price, so mark-only and worse-of eligibility read the same price and cannot disagree. Change 3 is
    /// INERT here — Mechanism Y + the mark carry the protection.
    function test_ge_regime_mark_equals_exec_change3_inert() public {
        uint256 floor = INITIAL_INDEX * 90 / 100; // band floor = index*(1 - delta)
        Probe memory pr = _probe(RATIO_EQ, DELTA, floor);

        // The band caps the settled discount at delta, which is <= ratio here, so the premium clamp never
        // binds: the mark is exactly the settled executable (AMM-EMA) price.
        assertLe(pr.index - pr.emaAmm, pr.index.mulWad(RATIO_EQ), "settled discount within the premium cap");
        assertEq(pr.mark, pr.emaAmm, "ge-regime: mark tracks the executable price EXACTLY (no divergence)");

        // Crux assertion (1), >= side: |mark - executablePrice| ~ 0 (exactly 0 here).
        assertEq(pr.mark, pr.emaAmm, "|mark - exec| == 0");

        // Crux assertion (2), >= side: eligibility is identical with/without Change 3 (no flip).
        assertEq(pr.markOnlyLiquidatable, pr.worseOfLiquidatable, "eligibility identical: Change 3 is inert");

        console2.log("[>= regime] index   ", pr.index);
        console2.log("[>= regime] emaAmm  ", pr.emaAmm);
        console2.log("[>= regime] mark    ", pr.mark);
        console2.log("[>= regime] |mark-exec|", pr.mark - pr.emaAmm);
        console2.log("[>= regime] healthAtMark (ppm)", pr.healthAtMark);
        console2.log("[>= regime] healthAtExec (ppm)", pr.healthAtExec);
    }

    /// maxPremiumRatio (3%) < delta (10%): at the band floor the mark clamps `ratio` below the index while
    /// the executable price sits `delta` below it, so the mark stays materially ABOVE the executable price.
    /// Mark-only eligibility reports HEALTHY while worse-of reports LIQUIDATABLE — Change 3 is LOAD-BEARING.
    function test_lt_regime_mark_above_exec_change3_loadbearing() public {
        uint256 floor = INITIAL_INDEX * 90 / 100;
        Probe memory pr = _probe(RATIO_LT, DELTA, floor);

        // The settled discount exceeds the premium cap, so the clamp saturates and the mark sits exactly at
        // index*(1 - ratio), STRICTLY above the executable price.
        assertGt(pr.index - pr.emaAmm, pr.index.mulWad(RATIO_LT), "settled discount exceeds the premium cap");
        assertEq(pr.mark, pr.index - pr.index.mulWad(RATIO_LT), "lt-regime: mark clamps at index*(1 - ratio)");
        assertGt(pr.mark, pr.emaAmm, "mark strictly above the executable price");

        // Crux assertion (1), < side: the divergence is on the order of (delta - ratio)*index. It reaches
        // that bound at the true band floor; the small shortfall (~1%) is EMA settling lag (the settled
        // emaAmm sits a hair above the floor), and it is bounded ABOVE by (delta - ratio)*index because the
        // band prevents emaAmm from going below index*(1 - delta).
        uint256 gap = pr.mark - pr.emaAmm;
        uint256 bound = (DELTA - RATIO_LT).mulWad(pr.index); // (delta - ratio)*index
        assertLe(gap, bound, "|mark - exec| bounded above by (delta - ratio)*index (band floor)");
        assertGe(gap, bound * 99 / 100, "|mark - exec| ~ (delta - ratio)*index at the floor (EMA-lag margin)");

        // Crux assertion (2), < side: eligibility FLIPS between mark-only and worse-of.
        assertFalse(pr.markOnlyLiquidatable, "mark-only: reports HEALTHY (mark hides the insolvency)");
        assertTrue(pr.worseOfLiquidatable, "worse-of (Change 3): reports LIQUIDATABLE");
        assertGe(pr.healthAtMark, int256(uint256(pr.liqMr)) * 3 / 2, "healthy at the mark is robust (~2x liqMr), not a boundary artifact");

        console2.log("[<  regime] index   ", pr.index);
        console2.log("[<  regime] emaAmm  ", pr.emaAmm);
        console2.log("[<  regime] mark    ", pr.mark);
        console2.log("[<  regime] |mark-exec|         ", gap);
        console2.log("[<  regime] (delta-ratio)*index ", bound);
        console2.log("[<  regime] healthAtMark (ppm)", pr.healthAtMark);
        console2.log("[<  regime] healthAtExec (ppm)", pr.healthAtExec);
    }

    /* ================================================================ 2. on-chain flip corroboration */

    /// The same flip, realized by the ACTUAL contract. Both regimes are driven to a depth (index*0.91,
    /// leaving band room for a small close swap) at which the position is executably-liquidatable, so the
    /// worse-of gate liquidates in BOTH. The counterfactual mark-only gate (computed in-test from the same
    /// on-chain mark) would liquidate in the `>= delta` regime too (agreement — Change 3 inert) but WOULD
    /// BLOCK in the `< delta` regime (the mark reads ~2x the liq threshold) — so eligibility flips between
    /// mark-only and worse-of ONLY in the `< delta` regime.
    function test_onchain_eligibility_flips_only_in_lt_regime() public {
        uint256 depth = INITIAL_INDEX * 91 / 100; // band room for a 0.1e6 close swap

        // --- ratio >= delta: worse-of liquidates AND mark-only would too (no flip) ---
        Probe memory ge = _probe(RATIO_EQ, DELTA, depth);
        assertEq(ge.mark, ge.emaAmm, "ge: mark == exec");
        assertTrue(ge.markOnlyLiquidatable, "ge: mark-only ALSO liquidatable (Change 3 changes nothing)");
        vm.prank(liqRec);
        ge.perp.liquidateTaker(ge.vPos, liqRec, 0.1e6); // worse-of gate: succeeds

        // --- ratio < delta: worse-of liquidates BUT mark-only would block (flip) ---
        Probe memory lt = _probe(RATIO_LT, DELTA, depth);
        assertGt(lt.mark, lt.emaAmm, "lt: mark strictly above exec");
        assertFalse(lt.markOnlyLiquidatable, "lt: mark-only would BLOCK (NotLiquidatable) - the mark hides it");
        assertTrue(lt.worseOfLiquidatable, "lt: worse-of (Change 3) liquidatable");
        vm.prank(liqRec);
        lt.perp.liquidateTaker(lt.vPos, liqRec, 0.1e6); // worse-of gate: succeeds where mark-only would not

        // The eligibility verdict differs between mark-only and worse-of ONLY in the `< delta` regime.
        assertEq(ge.markOnlyLiquidatable, ge.worseOfLiquidatable, "ge: no flip");
        assertTrue(lt.markOnlyLiquidatable != lt.worseOfLiquidatable, "lt: flip");

        console2.log("[>= regime @0.91] markOnly / worseOf", ge.markOnlyLiquidatable, ge.worseOfLiquidatable);
        console2.log("[<  regime @0.91] markOnly / worseOf", lt.markOnlyLiquidatable, lt.worseOfLiquidatable);
    }

    /* ------------------------------------------------------------------ helpers */

    /// @dev Pull the last RatesAndEmasRefreshed(Rates,PricePair) from recorded logs -> the settled EMAs.
    function _readEmas() internal returns (uint256 emaAmm, uint256 emaIndex) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 sig = keccak256("RatesAndEmasRefreshed((int88,uint64,uint64,uint40),(uint128,uint128))");
        for (uint256 i = logs.length; i > 0; i--) {
            if (logs[i - 1].topics[0] == sig) {
                (, PricePair memory emas) = abi.decode(logs[i - 1].data, (Rates, PricePair));
                return (uint256(emas.ammPrice), uint256(emas.index));
            }
        }
        revert("no RatesAndEmasRefreshed log");
    }

    /// @dev Taker health (ppm) and equity valued at `markX96`, replicating isHealthy() incl. accrued
    ///      funding/util. Used to compute BOTH eligibility verdicts from the same on-chain mark/exec.
    function _healthAtOn(Perp p, uint256 posId, uint256 markX96) internal view returns (int256 hbp, int256 equity) {
        Position memory pos = position(p, posId);
        Taker memory tk = takerDetails(p, posId);
        Cumulatives memory c = p.cumulatives();
        int256 d0 = int256(pos.delta.amount0());
        int256 funding = d0 * (c.fundingX96 - pos.lastCumlFundingX96) / int256(Q96);
        uint256 util;
        if (d0 > 0) util = uint256(d0) * (c.longUtilPaymentsX96 - tk.lastLongUtilPaymentsX96) / Q96;
        int256 settled = int256(uint256(pos.margin)) - funding - int256(util);
        int256 perpVal = d0 * int256(markX96) / int256(Q96);
        uint256 val = uint256(perpVal < 0 ? -perpVal : perpVal);
        equity = settled + perpVal + int256(pos.delta.amount1());
        hbp = equity <= 0 ? int256(0) : (equity * 1e6 / int256(val + 1));
    }

    /// @dev Open a throwaway short that pushes the AMM down (external so it can be tried in try/catch).
    function extShort(Perp p, int256 d, uint256 tag) external {
        openTaker(p, makeAddr(string(abi.encodePacked("pddpush", vm.toString(tag)))), pusher, 400e6, d);
    }

    /// @dev Walk the AMM down in short steps until it reaches `target`, staying inside the band.
    function _pushDownTo(Perp p, uint256 target) internal {
        for (uint256 i = 0; i < 400; i++) {
            (,, uint256 amm,) = p.poolState();
            if (amm <= target) return;
            try this.extShort(p, -0.2e6, i) {} catch { break; }
        }
    }
}
