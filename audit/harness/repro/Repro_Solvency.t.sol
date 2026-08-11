// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../../test/Base.sol";
import {Perp} from "../../../src/Perp.sol";
import {USDC, MIN_OPENING_MARGIN, Q96} from "../../../src/libraries/Constants.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";
import {IPricing} from "../../../src/interfaces/modules/IPricing.sol";
import {IFunding} from "../../../src/interfaces/modules/IFunding.sol";
import {IFees} from "../../../src/interfaces/modules/IFees.sol";
import {IMarginRatios} from "../../../src/interfaces/modules/IMarginRatios.sol";
import {IPriceImpact} from "../../../src/interfaces/modules/IPriceImpact.sol";
import {Pricing} from "../../../test/mocks/Pricing.sol";
import "../../../src/libraries/Structs.sol";
import "../../../src/libraries/Errors.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";

/// @title Repro_Solvency
/// @notice Foundry PoCs for the "solvency" execution-region audit findings, authored against the
///         pre-audit baseline (bugs PRESENT). Each test is written so it PASSES iff the vulnerability
///         is present: it asserts that the bad outcome actually occurs.
///
/// Shared mechanics used throughout:
/// - The mark price is `fairPrice(amm, index, emaAmm, emaIndex) = avg(amm, index + emaAmm - emaIndex)`.
///   Because `emaAmm` cancels the `index` term once EMAs converge, dropping the beacon INDEX does not
///   move the converged mark; instead it opens a large funding basis `(emaAmm - emaIndex)` that DRAINS
///   a long's margin over time (funding). That is the lever the unit suite uses to make a taker
///   liquidatable, and it is the lever used here.
/// - The beacon registered by Base uses an ECDSA verifier whose signer has no known key, so we move the
///   index by mocking `IBeacon.index()` (equivalent to the unit suite's `updateBeacon`).
contract Repro_Solvency is Base {
    using FixedPointMathLib for *;
    using SafeCastLib for *;

    IBeacon internal beacon;
    Perp internal perp;

    address internal attacker;
    address internal victim;
    address internal donor;
    address internal liqRec;
    address internal traderB;

    function setUp() public override {
        super.setUp();
        (IBeacon b, Perp p,) = deployBeaconAndPerp();
        beacon = b;
        perp = p;

        attacker = makeAddr("repro_attacker");
        victim = makeAddr("repro_victim");
        donor = makeAddr("repro_donor");
        liqRec = makeAddr("repro_liqRec");
        traderB = makeAddr("repro_traderB");
    }

    /* ------------------------------------------------------------------ helpers */

    /// @dev Mock the beacon index (persists across state reverts; cheatcode, not EVM state).
    function _setIndex(uint256 idx) internal {
        vm.mockCall(address(beacon), abi.encodeWithSignature("index()"), abi.encode(idx));
    }

    /// @dev Open the proven two-maker book (narrow inner + wide outer) that supports a 0.4-perp taker.
    function _openBook() internal returns (uint256 m1, uint256 m2) {
        m1 = openMaker(perp, makeAddr("m1o"), makeAddr("m1h"), 100e6, 335000000, 38700, 39540);
        m2 = openMaker(perp, makeAddr("m2o"), makeAddr("m2h"), 100e6, 70000000, 36870, 40950);
    }

    /// @dev Drive funding drain: set index, then touch across a short and a long interval.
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

    function _perpUsdc() internal view returns (uint256) {
        return usdc.balanceOf(address(perp));
    }

    /// @dev Sum of tracked collateral/liability buckets (what the protocol thinks it holds/owes).
    function _buckets() internal view returns (uint256) {
        SolvencyState memory ss = perp.solvencyState();
        FeeFund memory ff = perp.feeFund();
        return uint256(ss.totalMargin) + uint256(ss.badDebt) + uint256(ff.insurance) + uint256(ff.creatorFees)
            + uint256(ff.protocolFees);
    }

    /* ==================================================================== rd1-H-11 */

    /// rd1-H-11: Bad-Debt Socialization Uses Inflated totalMargin
    /// After an insolvent full taker liquidation, `accountBadDebt()` records the shortfall but
    /// `closeTaker(remainingEquity==0)` deletes the position WITHOUT removing its stale margin from
    /// `solvencyState.totalMargin`. So totalMargin keeps counting the closed position's margin and ends
    /// up strictly larger than the sum of the margins that still back live positions.
    function test_rd1_H_11_inflated_total_margin() public {
        (uint256 m1, uint256 m2) = _openBook();
        uint256 vPos = openTaker(perp, victim, victim, 10e6, 0.4e6); // long

        // Deep index drop -> heavy funding drain -> full liquidation realizes negative equity.
        _drain(INITIAL_INDEX / 2, 1 hours, 1 days);

        vm.prank(liqRec);
        perp.liquidateTaker(vPos, liqRec, _fullTaker(vPos));

        uint128 badDebt = perp.solvencyState().badDebt;
        uint128 totalMargin = perp.solvencyState().totalMargin;

        // The only live positions are the two makers; their stored margins were never touched.
        uint256 liveMargin = uint256(position(perp, m1).margin) + uint256(position(perp, m2).margin);

        // Bug present: an insolvent close created bad debt, yet totalMargin still exceeds the margin
        // that actually backs live positions by (approximately) the deleted taker's stale margin.
        assertGt(badDebt, 0, "expected bad debt from insolvent close");
        assertGt(totalMargin, liveMargin, "totalMargin should be inflated by stale closed-position margin");
    }

    /* ==================================================================== rd2-H-02 */

    /// rd2-H-02: Insurance Spend Skews Solvency
    /// Insurance fees are removed from totalMargin when charged. When insurance later COVERS a loss,
    /// `accountBadDebt()` only debits `feeFund.insurance` and never reconciles it back into the margin
    /// buckets. The covered USDC neither leaves the contract (owner is paid 0) nor is re-credited, so the
    /// tracked buckets fall by more than the actual USDC balance: collateral becomes orphaned.
    function test_rd2_H_02_insurance_spend_skews_solvency() public {
        _openBook();
        uint256 vPos = openTaker(perp, victim, victim, 10e6, 0.4e6); // long

        // Pre-fund insurance so the coming loss is fully insurance-covered (no bad debt).
        uint128 D = 30e6;
        deal(USDC, donor, D);
        vm.startPrank(donor);
        SafeTransferLib.safeApprove(USDC, address(perp), D);
        perp.donate(D);
        vm.stopPrank();

        _drain(INITIAL_INDEX / 2, 1 hours, 1 days);

        uint256 bucketsBefore = _buckets();
        uint256 usdcBefore = _perpUsdc();

        vm.prank(liqRec);
        perp.liquidateTaker(vPos, liqRec, _fullTaker(vPos));

        uint256 bucketsAfter = _buckets();
        uint256 usdcAfter = _perpUsdc();

        // Loss was absorbed by insurance, so no bad debt was recorded.
        assertEq(perp.solvencyState().badDebt, 0, "loss should be insurance-covered, not bad debt");

        uint256 bucketsDrop = bucketsBefore - bucketsAfter;
        uint256 usdcDrop = usdcBefore - usdcAfter; // only the liq fee actually left the contract

        // Bug present: tracked buckets dropped by MORE than the USDC that left (by ~the covered loss),
        // i.e. the insurance spend was not reconciled back into solvency accounting.
        assertGt(bucketsDrop, usdcDrop, "insurance spend not reconciled: buckets diverge from USDC held");
    }

    /* ==================================================================== rd2-H-05 */

    /// rd2-H-05: Uninsured bad debt omitted from socialization claim base
    /// When realized loss exceeds insurance, `accountBadDebt()` books only `badDebt` and does NOT add the
    /// unpaid claim to `totalMargin`. Subsequent outgoing claims are then haircut by `socializeLoss()`
    /// against `badDebt/totalMargin`. Because the denominator omits the shortfall, exits are
    /// over-haircut versus the recommended `totalMargin + badDebt` base.
    function test_rd2_H_05_uninsured_debt_omitted_from_claim_base() public {
        _openBook();
        uint256 vPos = openTaker(perp, victim, victim, 10e6, 0.4e6); // long, will be liquidated
        uint256 bPos = openTaker(perp, traderB, traderB, 30e6, -0.4e6); // short, stays healthy

        // No donation: insurance stays ~0 so the loss becomes UNINSURED bad debt.
        _drain(INITIAL_INDEX / 2, 1 hours, 1 days);

        vm.prank(liqRec);
        perp.liquidateTaker(vPos, liqRec, _fullTaker(vPos));

        uint256 BD = uint256(perp.solvencyState().badDebt);
        uint256 TM = uint256(perp.solvencyState().totalMargin);
        assertGt(BD, 0, "expected uninsured bad debt");

        // Healthy trader B withdraws margin (no swap => a single, isolated socializeLoss call).
        uint256 X = 10e6;
        AdjustTakerParams memory ap =
            AdjustTakerParams({posId: bPos, marginDelta: -10e6, perpDelta: 0, amt1Limit: 0});

        uint256 recvBefore = usdc.balanceOf(traderB);
        vm.prank(traderB);
        perp.adjustTaker(ap);
        uint256 received = usdc.balanceOf(traderB) - recvBefore;

        uint256 feeCharged = BD - uint256(perp.solvencyState().badDebt); // socialized haircut

        // The haircut matches the BUGGY base (denominator == totalMargin, excluding bad debt) ...
        assertEq(feeCharged, X.fullMulDivUp(BD, TM), "haircut uses totalMargin base (excludes bad debt)");
        assertEq(received, X - feeCharged, "payout consistent with buggy haircut");
        // ... and is strictly larger than under the recommended (totalMargin + badDebt) claim base.
        assertGt(feeCharged, X.fullMulDivUp(BD, TM + BD), "exit is over-haircut vs corrected claim base");
    }

    /* ==================================================================== rd2-H-03 */

    /// rd2-H-03: Taker Liquidation Sandwich
    /// Taker liquidation swaps close the victim with NO victim-side quote bound (only exact perp fill +
    /// the general price-impact band). A searcher can push the AMM adversely first, forcing the victim to
    /// realize a worse `amount1`. Demonstrated by liquidating the identical victim twice from the same
    /// state (foundry state snapshot): once cleanly, once after an attacker AMM push. The sandwiched
    /// close leaves the victim strictly worse off.
    function test_rd2_H_03_liquidation_sandwich() public {
        _openBook();
        uint256 vPos = openTaker(perp, victim, victim, 10e6, 0.4e6); // long

        _drain(INITIAL_INDEX * 11 / 20, 1 hours, 1 days); // liquidatable, clean partial has positive residual

        uint128 part = _fullTaker(vPos) / 10;

        uint256 sid = vm.snapshotState();

        // Path A: honest partial liquidation.
        vm.prank(liqRec);
        perp.liquidateTaker(vPos, liqRec, part);
        Position memory a = position(perp, vPos);
        int256 legA = int256(uint256(a.margin)) + int256(a.delta.amount1());
        uint128 badDebtA = perp.solvencyState().badDebt;

        vm.revertToState(sid);

        // Path B: attacker front-runs by pushing AMM down (a short), then the SAME partial liquidation.
        openTaker(perp, attacker, attacker, 20e6, -0.1e6);
        vm.prank(liqRec);
        perp.liquidateTaker(vPos, liqRec, part);
        Position memory bpos = position(perp, vPos);
        int256 legB = int256(uint256(bpos.margin)) + int256(bpos.delta.amount1());
        uint128 badDebtB = perp.solvencyState().badDebt;

        // Bug present: with no victim quote protection the sandwiched close is strictly worse for the
        // victim (lower residual equity leg and/or more bad debt).
        assertTrue(legB < legA || badDebtB > badDebtA, "sandwich extracted value from the victim");
    }

    /* ==================================================================== rd2-H-01 */

    /// rd2-H-01: Spot-Mark Backstops Can Seize Healthy Positions
    /// `backstopTaker` decided eligibility from `markPrice(snap.spots, ...)`, whose pre-A formula gave the
    /// live AMM spot 50% weight. An attacker could push spot within the band to flip a not-backstoppable
    /// position into backstop range and seize the NFT — a transient, same-block move acted on as if settled.
    ///
    /// Reworked for Mechanism A: the victim is brought a hair above the 2% backstop threshold by a GENUINE,
    /// settled AMM decline (index held; the AMM walked down within Y's band and its EMA settled there), so at
    /// the honest state the index-anchored mark equals the settled executable price and the position is not
    /// eligible. A fresh SAME-BLOCK push to the band floor then attempts the seizure. Pre-A the spot-weighted
    /// mark dropped and the NFT was seized; under Mechanism A the eligibility reference is the index-anchored
    /// mark (no live-spot input) plus the same-block-frozen executable EMA, so the transient push moves
    /// neither and the seizure fails. PASSES (seizes) pre-A; FLIPS (no seizure) under the fix.
    function test_rd2_H_01_spot_mark_backstop_seizes_healthy() public {
        // Deep wide maker (capacity) + deep low maker (short capacity toward the band floor).
        openMaker(perp, makeAddr("h01_dw_o"), makeAddr("h01_dw_h"), 100_000e6, 1.5e9, 36870, 40950);
        openMaker(perp, makeAddr("h01_dm_o"), makeAddr("h01_dm_h"), 150e6, 50000000, 33000, 36870);

        uint256 vPos = openTaker(perp, victim, victim, 12.5e6, 2.0e6); // long

        // Genuine settled AMM decline to ~index*0.92 (index unchanged): the long ends a hair above its 2%
        // backstop threshold at the settled executable price, which equals the index-anchored mark.
        _pushDownTo(perp, INITIAL_INDEX * 92 / 100);
        for (uint256 i = 0; i < 3; i++) {
            perp.touch();
            skip(15 minutes);
            perp.touch();
        }

        uint256 sid = vm.snapshotState();

        // Path A: honest backstop attempt (no fresh push) is NOT eligible.
        bool honestSeized = _tryBackstop(vPos);

        vm.revertToState(sid);

        // Path B: attacker pushes the AMM spot down to the band floor in the same block, then backstops.
        _pushToBandFloor(perp);
        bool manipSeized = _tryBackstop(vPos);

        // Bug present (pre-A): the transient spot move flips eligibility and seizes the NFT.
        assertFalse(honestSeized, "position was not backstoppable at the honest settled price");
        assertTrue(manipSeized, "manipulated spot enabled seizure");
        if (manipSeized) assertEq(perp.ownerOf(vPos), attacker, "NFT seized to attacker");
    }

    /// @dev Walk the AMM down in short steps until the next step would breach Y's band floor.
    function _pushToBandFloor(Perp p) internal {
        for (uint256 i = 0; i < 400; i++) {
            try this.extShort(p, -0.2e6, 1_000_000 + i) {} catch { return; }
        }
    }

    function _tryBackstop(uint256 posId) internal returns (bool ok) {
        uint128 marginIn = 100e6; // ample, so failure means "not eligible", not "under-margined"
        deal(USDC, attacker, marginIn);
        vm.startPrank(attacker);
        SafeTransferLib.safeApprove(USDC, address(perp), marginIn);
        try perp.backstopTaker(posId, marginIn, attacker) {
            ok = true;
        } catch {
            ok = false;
        }
        vm.stopPrank();
    }

    /* ==================================================================== rd3-H-09 */

    /// rd3-H-09: Mark-AMM divergence hides executable insolvency
    /// Taker liquidation eligibility is gated on the MARK, but the position settles against the AMM. Under
    /// Mechanism A the mark is index-anchored: `mark = index + clamp(emaAmm - emaIndex, ±index·ratio)`. The
    /// finding manifests precisely when the mark's premium cap `ratio` is TIGHTER than the price-impact band
    /// half-width `delta`: at the band floor the AMM (and its settled EMA) sit `delta` below the index, but
    /// the mark clamps only `ratio` below it, so the mark stays materially ABOVE the price a close realizes.
    /// A long whose equity at the executable floor is below its liquidation threshold (it SHOULD be
    /// liquidatable) still reads healthy at the clamped mark, so a mark-only gate blocks liquidation.
    ///
    /// This PoC was reworked: its original multi-swap ratchet is blocked by the (Mechanism Y) index-anchored
    /// band, and with `ratio == delta` the index-anchored mark tracks the settled executable price so the
    /// finding is subsumed by Y. Here we use the faithful config `ratio(3%) < delta(10%)` and drive the AMM
    /// to the settled floor WITHIN the band. It PASSES (liquidation blocked) on the pre-part-2 code (mark-only
    /// eligibility) and FLIPS once eligibility also keys on the settled executable price (Mechanism A part 2).
    function test_rd3_H_09_mark_amm_divergence_hides_insolvency() public {
        // Market whose mark premium cap (3%) is below the price-impact band delta (10%).
        Pricing tight = new Pricing(0.03e18);
        (, Perp p9,) = deployBeaconAndPerp(
            IPricing(address(tight)),
            IFunding(address(funding)),
            IFees(address(fees)),
            IMarginRatios(address(marginRatios)),
            IPriceImpact(address(priceImpact))
        );

        // Deep wide maker (long+short capacity) + deep low maker (short capacity toward the band floor).
        openMaker(p9, makeAddr("h09_dw_o"), makeAddr("h09_dw_h"), 100_000e6, 1.5e9, 36870, 40950);
        openMaker(p9, makeAddr("h09_dm_o"), makeAddr("h09_dm_h"), 150e6, 50000000, 33000, 36870);

        // Moderately-levered long: healthy at the clamped mark, underwater at the executable close price.
        uint256 vPos = openTaker(p9, victim, victim, 14e6, 2.0e6);
        uint24 liqMr = position(p9, vPos).liqMarginRatio;
        (,, uint256 ammBefore,) = p9.poolState();

        // Walk the AMM down to ~index*0.92 (just above the index*0.90 band floor, leaving band room for the
        // close swap) with shorts — WITHIN Y's band — then settle the AMM-EMA there across blocks, so the
        // executable price is genuinely low (a same-block-only push would be, correctly, ignored by the
        // part-2 same-block guard).
        _pushDownTo(p9, INITIAL_INDEX * 92 / 100);
        for (uint256 i = 0; i < 4; i++) {
            p9.touch();
            skip(15 minutes);
            p9.touch();
        }

        (,, uint256 ammFloor,) = p9.poolState();
        assertLt(ammFloor, ammBefore, "AMM (executable) price walked down within the band");

        // At the executable close price the long is BELOW its liquidation threshold, yet equity is still
        // positive: the risk is hidden by the mark, not yet a realized loss.
        (int256 hExec, int256 eqExec) = _healthAtOn(p9, vPos, ammFloor);
        assertGt(eqExec, 0, "positive equity at the executable price (hidden risk, not yet realized)");
        assertLt(hExec, int256(uint256(liqMr)), "under-collateralized at the executable close price");

        // At the index-anchored mark, clamped at index*(1-3%) = index*0.97 (well above the executable
        // index*0.90 floor), the position still reads healthy: the mark hides the executable insolvency.
        uint256 markClamped = INITIAL_INDEX.mulWad(1e18 - 0.03e18);
        (int256 hMark,) = _healthAtOn(p9, vPos, markClamped);
        assertGe(hMark, int256(uint256(liqMr)), "healthy at the (clamped) index-anchored mark");

        // Mark-only eligibility blocks the liquidation (bug present); part-2 executable-price eligibility
        // flips it. A PARTIAL close (small enough to keep the AMM inside Y's band) isolates the eligibility
        // gate from any price-impact revert on the close swap.
        vm.expectRevert(NotLiquidatable.selector);
        vm.prank(liqRec);
        p9.liquidateTaker(vPos, liqRec, 0.1e6);
    }

    /// @dev Taker health (ppm) and equity valued at `markX96`, replicating isHealthy() incl. accrued funding.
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
        openTaker(p, makeAddr(string(abi.encodePacked("h09push", vm.toString(tag)))), attacker, 400e6, d);
    }

    /// @dev Walk the AMM down (in short steps) until it reaches `target`, staying inside Y's band.
    function _pushDownTo(Perp p, uint256 target) internal {
        for (uint256 i = 0; i < 400; i++) {
            (,, uint256 amm,) = p.poolState();
            if (amm <= target) return;
            try this.extShort(p, -0.2e6, i) {} catch { break; }
        }
        (,, uint256 amm,) = p.poolState();
        require(amm <= target, "cannot push AMM to target");
    }

    /* ==================================================================== rd1-H-07 */

    /// rd1-H-07: Insurance Fund Charged For Solvent Positions
    /// On FULL maker liquidation the eligibility uses full marked equity, but the bad-debt step uses
    /// `equity = netMargin + pos.delta.amount1()` and IGNORES the residual perp `amount0()`. When the USD
    /// leg is negative, `accountBadDebt()` charges insurance / records bad debt even though the residual
    /// perp exposure is preserved and converted into a taker position the owner keeps.
    ///
    /// STATUS partial: reaches the buggy conversion branch (bad debt booked on the USD leg while a nonzero
    /// residual perp is retained). The residual's sign / profitability is not tuned here; the point is
    /// that `amount0` is excluded from the bad-debt equity while it is kept by the owner.
    function test_rd1_H_07_insurance_charged_for_solvent_maker_residual() public {
        // Proven maker-conversion setup (index UP so the taker-facing maker leg loses), pushed longer in
        // time so the maker's settled margin goes negative and the bad-debt branch is exercised.
        uint256 m1 = openMaker(perp, makeAddr("h07_m1o"), makeAddr("h07_m1h"), 100e6, 335000000, 38700, 39540);
        openMaker(perp, makeAddr("h07_m2o"), makeAddr("h07_m2h"), 100e6, 70000000, 36870, 40950);
        openTaker(perp, victim, victim, 10e6, 0.4e6); // consumes maker1 liquidity

        _setIndex(INITIAL_INDEX * 3 / 2);
        perp.touch();
        skip(1 hours);
        perp.touch();
        skip(12 weeks); // heavy funding drain to force negative settled maker margin
        perp.touch();

        uint128 insuranceBefore = perp.feeFund().insurance;

        vm.prank(liqRec);
        perp.liquidateMaker(m1, liqRec, makerDetails(perp, m1).liquidity); // full removal

        Position memory pos = position(perp, m1);
        uint128 badDebt = perp.solvencyState().badDebt;
        bool insuranceSpent = perp.feeFund().insurance < insuranceBefore;

        // The USD leg was treated as bad debt / drew insurance ...
        assertTrue(badDebt > 0 || insuranceSpent, "USD leg booked as bad debt / drew insurance");
        // ... while a nonzero residual perp exposure (amount0, excluded from the equity check) is retained
        // by the converted position and its USD leg was zeroed out.
        assertTrue(pos.delta.amount0() != 0, "residual perp exposure retained despite bad-debt charge");
        assertEq(pos.delta.amount1(), 0, "USD leg zeroed after residual netting");
    }
}
