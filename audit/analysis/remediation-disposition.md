# Perp City Rework — Remediation Disposition Queue

_Generated from `reclustered.json` + `remediation-review.md`. Range `4bbe554..main` (`1cce104`): 24 commits, 3 empty merge commits, **21 content commits** dispositioned below, plus two never-merged fix branches and a 15-branch `fix/*` trove._

## Headline

Of the 21 shipped remediation commits, **5 land as-is (KEEP)**, **11 need to be redone inside the reworked architecture (REWORK-DEEPER)**, and **5 are dropped**. The single most important finding of this pass is that point-fixing manufactured severity: **6 commits spawned later findings**, and one — `c069743`'s `marginDelta`-sign gate for a High — spawned a *Critical* (rd3-C-01) that describes the introduced line verbatim. Only **one** commit is decentralization-flagged (`1d3cc6c`, which documents a zero-delay timelock as intentional — defending exactly the trusted surface mechanism P removes). The keep queue is small but high-value: `d04fdd6` is the only Critical (rd2-C-01) any merged work actually closes, and it ports cleanly. Meanwhile **two Criticals-worth of real fixes were never merged** — `origin/C-02-fix` (rd2-C-02, Critical) and `origin/h-05-fix` (rd2-H-05, High) both target findings fully open at the baseline. The rework's leverage is structural, not per-commit: five mechanisms (B, E, H, J, L) each subsume several of the shipped point-fixes into one change, so the disposition below is organized to show which single structural fix retires which cluster of patches — and the ~883 lines of shipped tests are the most reusable artifact in the range, because most encode invariants that are true at baseline and survive the restructure.

## Disposition table

| sha | subject | finding(s) | mech | bucket | dec-flag | spawned | rationale (short) |
|---|---|---|---|---|---|---|---|
| `9319f9c` | agentic audit workflow | none (CI) | — | KEEP | — | — | Pure CI/tooling; zero trust surface. |
| `3924ed2` | m-16 fix | rd1-M-16 | E | KEEP | — | — | Fee sized off pre-action mark; correct basis. Absorbed textually by `5756aa1` — port invariant+test. |
| `d04fdd6` | "h-02 fix" (rd2-C-01) | **rd2-C-01 (C)** | F | KEEP | — | — | Replay from `snap.tick`; closes the only merged-addressed Critical. **Highest-priority port.** |
| `88ac7f1` | l-08 fix | rd1-L-08 | E | KEEP | — | — | Removes downward `isHealthy` bias at the shared primitive; right locus. |
| `6ba93db` | m-12 fix | rd1-M-12 | T | KEEP | — | — | `beforeInitialize` restricts pool init to the immutable factory; anti-grief, factory stays open. |
| `c069743` | h-06 fix | rd1-H-06 | B | REWORK | — | rd3-C-01 | Gates on `marginDelta` sign + persists a ratio — **spawned a Critical**. Gate on exposure delta. |
| `c603d7d` | l-03 fix | rd1-L-03 | S | REWORK | — | — | Relocates constants; cluster wants constructor immutables. |
| `9b362ad` | l-01 fix | rd2-L-01 | M | REWORK | — | — | Checked revert but field stays uint128; fold into accumulator widening. Keep as 6-line interim. |
| `89699b5` | m-05 fix | rd1-M-05, rd1-M-15 | J | REWORK | — | rd3-M-12 | Right seam, but accrues **through the outgoing beacon** — freezes on a broken oracle. |
| `6e07e2f` | internal fee accounting | rd1-H-04 | E | REWORK | — | rd3-M-10, rd3-L-13, rd3-I-17 | Correct direction, but an independent bitmap re-walk; reuse the swap's per-step amounts. |
| `ee618bd` | l-12 fix | rd1-L-12 | G | REWORK | — | — | Checked cast at the wrong locus; belongs inside the `readIndex()` domain-validation seam. |
| `5c5af96` | m-06 fix | rd1-M-06 | A | REWORK | — | rd3-I-22 | Right post-action health invariant, E6-floored comparison too strict. Cross-multiply exact. |
| `08e2efb` | h-03 fix | rd1-H-03 | J | REWORK | — | — | Correct rule, but threads a 6th arg; re-do as `checkpoint()`/`touch`. |
| `5756aa1` | m-08 fix (+m-16) | rd1-M-08, rd1-M-16 | E,L | REWORK | — | rd3-M-05, rd2-I-18 | Fee-inclusive predicate on `liquidate*` but **not `backstop*`** — asymmetry spawned two findings. |
| `47ca72b` | h-07 fix | rd1-H-07 | H | REWORK | — | rd2-H-06 | Substitutes `revert NegativeMargin()` for valuation — **made positions un-liquidatable**. |
| `7d79225` | owner+amounts in events | none (issue #192) | — | REWORK | — | — | Product-driven, ABI-breaking; fold into single-emit-site refactor. |
| `4993a1a` | m-11 fix | rd1-M-11 | N | DROP | — | — | Comments-only; ratifies liquidation-can-revert that mechanism N reverses. |
| `1d3cc6c` | timelock comment | rd1-L-05 | P | **DROP** | **⚑** | — | Comments-only; asserts zero-delay timelock is intentional — defends the trusted surface P removes. |
| `e33e801` | sFullMulDiv docs | rd1-L-07 | E | DROP | — | — | Natspec-only; blesses the rounding direction mechanism E reverses. Fix explicitly declined. |
| `3f25c9b` | library split | none (EIP-170) | — | DROP | — | — | Code motion of tick code the F cluster deletes; re-solve size after the rework. |
| `a20db7d` | l-09 fix | rd1-L-09 | K | DROP | — | — | Comments-only; documents reward-haircut behavior mechanism K exempts. |

## Queue 1 — KEEP (land as-is)

Five commits carry forward with no rework. Trust-neutral, mechanical, at the right locus.

- **`d04fdd6` — rd2-C-01 (Critical), mech F.** _Highest priority._ Sets the zero-for-one replay start tick to `snap.tick` (was `snap.tick-1`) and tightens the break to `nextTick <= endingTick`, so PerpCity's funding/LP outside-growth crosses the same boundary Uniswap V4 crossed. The only Critical addressed by any merged work. **Porting caveat:** the flaw survives rollback (baseline `PerpLogic.sol:982`), but the two halves do not port identically — the `tick = startingTick` half maps 1:1; the `<`→`<=` break half was derived against the LP-fee segment loop from `6e07e2f`, so at baseline it must be ported **with its own regression test** (retarget the fee-split assertion to the `s.ticks[T]` funding-outside flip).
- **`6ba93db` — rd1-M-12, mech T.** `beforeInitialize` hook rejects pool init unless `sender == PERP_FACTORY` (immutable). Anti-grief invariant, not a privileged knob; factory stays permissionless.
- **`88ac7f1` — rd1-L-08, mech E.** `posVal == 0 ? 1 : posVal` denominator in `isHealthy` removes the downward margin-ratio bias on tiny positions at the shared primitive. Carry its fuzz harness (hold-with-parent — coupled to the `isHealthy` signature).
- **`3924ed2` — rd1-M-16, mech E.** Fee sized off the pre-action `snap.markPrice`, not the post-swap price the liquidation moved. The literal hunk is textually absorbed by `5756aa1`; port the pre-action-mark **invariant + test**, not the raw lines.
- **`9319f9c` — CI workflow.** No contract surface. Trust-neutral. Carry as-is.

## Queue 2 — REWORK-DEEPER (grouped by the structural change that subsumes them)

Eleven commits. Grouped so a reader sees which single mechanism-level change retires which point-fixes.

### Mechanism B — key the margin gate on exposure change, not `marginDelta` sign
- **`c069743` (h-06).** Gates on `p.marginDelta < 0 ? initMarginRatio : liqMarginRatio` and persists `Position.initMarginRatio`. This is the exact anti-pattern; it **spawned rd3-C-01 (Critical)**. Structural fix: gate on exposure delta, require initial margin whenever exposure increases/flips, read the ratio live from `modules.marginRatios`, stop persisting ratios on `Position`.

### Mechanism J — checkpoint/settle accrual before any rate/oracle/config boundary
Both commits below reduce to one `checkpoint()`/`touch()` seam.
- **`08e2efb` (h-03).** Correct rule (store the pre-swap EMA after idle), wrong plumbing — threads a 6th `PricePair` arg through all seven `refreshRatesAndEmas` call sites. Re-do as `checkpoint()`, not a threaded arg.
- **`89699b5` (m-05, m-15).** Accrues before installing a new module — right seam, but accrues **through the outgoing beacon**, so a broken `index()` freezes the market and blocks its own replacement (**spawned rd3-M-12**). The migration path must tolerate a dead old oracle.

### Mechanism E — fix the fee basis / round conservatively
- **`6e07e2f` (h-04).** Replaces post-swap `donate()` with per-path LP-fee accrual — correct direction, but an **independent** bitmap re-walk that re-derives volume per segment (**spawned rd3-M-10, rd3-L-13, rd3-I-17**). Reuse the actual swap's per-step amounts with consistent rounding and delete the dead donate path.
- _(`3924ed2` and `88ac7f1` are the E cases clean enough to KEEP; `5756aa1` carries an E leg, below.)_

### Mechanism L (+E) — fold all mandatory settlement costs into the eligibility/health valuation
- **`5756aa1` (m-08, +m-16).** Folds `liqFeeAmt` into the `isHealthy` gate and sizes the fee off the pre-swap mark — but applies the fee-inclusive predicate to `liquidate*` **only, not `backstop*`** (**spawned rd3-M-05, rd2-I-18**) and omits close swap fees and the bad-debt/lazy-loss haircut. Rework as **one shared cost-inclusive valuation** (`settlementQuote()`) used by both liquidate and backstop.

### Mechanism H — make maker→taker conversion replicate `openTaker`
- **`47ca72b` (h-07).** Stops insurance being spent on solvent makers, but substitutes `if (netMargin < 0) revert NegativeMargin()` for valuation — a fee-insolvent maker with residual inventory now **cannot be fully liquidated at all** (**spawned rd2-H-06, High**). Structural fix: net funding + residual `amount0` into close-equity and enforce `MIN_OPENING_MARGIN` before storing the taker. (The `fix/*` trove already holds three H fragments — see below.)

### Mechanism A — post-action health-improved invariant with exact precision
- **`5c5af96` (m-06).** Adds the right post-action `healthImproved()` invariant to both liquidation paths, but compares health **floored to E6**, rejecting atom-scale liquidations within capacity slack (**spawned rd3-I-22**). Re-implement with a cross-multiplied exact-ratio comparison, preserving the `OI <= capacity` check.

### Mechanism G — validate the index against the price domain before downcast
- **`ee618bd` (l-12).** Swaps a bare `uint128(...)` for a checked `.toUint128()` — correct but at the wrong locus; standalone it only converts a corrupt beacon value into a DoS revert. Re-implement inside a `readIndex()` seam that domain-validates before downcast.

### Mechanism M — accumulate in checked wide arithmetic and widen the stored field
- **`9b362ad` (l-01).** Moves the `badDebt +=` out of `unchecked` so it reverts at the uint128 ceiling — a fail-safe, but keeps the field uint128. Fold into the accumulator widening (which supersedes the revert path and inverts its 5th test); keep the 6-line checked change **only as an interim** until widening lands.

### Deployment / product (no cluster remediation, but real work)
- **`c603d7d` (l-03), mech S.** Relocates hardcoded `POOL_MANAGER`/`USDC` into a swappable config file — still compile-time constants. Cluster S wants **constructor immutables** (also the decentralization-aligned target: no setter, no knob).
- **`7d79225` (events).** ABI-breaking indexer-attribution change (owner + deltas on 7 events). Fold into the **single-emit-site refactor**; deploy in lockstep with the indexer ABI bump + Goldsky backfill (issue #192).

## Queue 3 — DROP

| sha | subject | mech | reason | why |
|---|---|---|---|---|
| `1d3cc6c` | timelock comment | P | **trusted-surface** ⚑ | Comments-only asserting a zero-delay timelock is intentional — defends exactly the trusted surface mechanism P removes (nonzero min delay + expiry + owner-epoch). Decentralization-flagged. |
| `4993a1a` | m-11 fix | N | feature-removed | Comments-only; ratifies liquidation-can-revert / rely-on-backstop, the behavior mechanism N reverses (try/catch payout + unblockable fallback). Finding stays open. |
| `a20db7d` | l-09 fix | K | feature-removed | Comments-only; documents that socialization can haircut the liq-fee payout — the opposite of mechanism K, which exempts reward payouts. |
| `e33e801` | sFullMulDiv docs | E | feature-removed | Natspec-only; blesses round-toward-zero, the rounding direction mechanism E reverses. Commit body explicitly declines the code fix. |
| `3f25c9b` | library split | — | feature-removed | EIP-170 code motion of the exact tick-crossing code the F cluster deletes; churns soon-to-be-dead code. Re-solve contract size after the rework lands. |

None are dropped as _inherent-permissionless_ (the "the behavior is fine, no fix needed" reason) — every dropped finding is real and stays open; these commits simply don't fix them. Four of the five are comments that ratify behavior their own cluster reverses; the fifth is code motion.

## Point-fixing manufactured severity

Six commits spawned later findings — this is the core argument for reworking rather than cherry-picking.

| commit | mech | spawned | manufactured defect |
|---|---|---|---|
| `c069743` (h-06) | B | **rd3-C-01 (Critical)** | `marginDelta`-sign gate → notional can grow at zero/positive margin, checked only at the liquidation ratio. A High's fix produced a Critical. |
| `47ca72b` (h-07) | H | **rd2-H-06 (High)** | `revert NegativeMargin()` in place of valuation → fee-insolvent maker with residual inventory is un-liquidatable. |
| `6e07e2f` (fee accounting) | E | rd3-M-10, rd3-L-13, rd3-I-17 | Independent bitmap re-walk diverges from the actual swap's per-step amounts. |
| `5756aa1` (m-08) | E,L | rd3-M-05, rd2-I-18 | Fee-inclusive predicate on `liquidate*` but not `backstop*` → minimal backstop can hand over an already-liquidatable NFT. |
| `89699b5` (m-05) | J | rd3-M-12 | Accrues through the outgoing beacon → a broken `index()` freezes the market and blocks its own module replacement. |
| `5c5af96` (m-06) | A | rd3-I-22 | E6-floored health comparison rejects legitimate atom-scale liquidations. |

## Never-merged Criticals + the `fix/*` trove

**Two real fixes for open baseline findings never landed** — the most actionable result of the review.

- **`origin/C-02-fix` → rd2-C-02 (Critical).** Adds a `residualPerps` term into the health denominator (`posVal`), closing the collateral-withdrawal / margin-evasion path. Confirmed open at baseline (`PerpLogic.sol:886` is `posVal = liquidityVal;`). **Rework-deeper:** it fixes only the health-denominator half; mechanism F's structural change also reclassifies material residual to taker and books `amount0` into OI via `updateOpenInterest` (still skipped), so rd3-M-21's utilization-fee evasion survives. Carry the `zeroFloorSub` denominator patch and complete it with the mechanism-H conversion fragments from the trove.
- **`origin/h-05-fix` → rd2-H-05 (High).** Changes the socialization haircut denominator from `margin` to `margin + debt` (`PerpLogic.sol:846`), removing a saturation cliff at `debt == margin`. Confirmed open at baseline; one-line accounting formula, trust-neutral. **Keep** (re-apply the 3-line hunk as an interim, port the 66-line `SocializeLoss.t.sol` regardless). Caveat: needs the accumulator widening to be safe under `unchecked`; landing note — logic moved to `PerpAmmLogic.sol` post-refactor, port back to `PerpLogic.sol:846`.
- **`origin/agentic-audit-fixes` → obsolete, safe to delete.** Merge-base is an ancestor of the baseline; every change already in the baseline tree. No cherry-pick candidates.

**`fix/*` trove (15 branches).** Not yet dispositioned per-commit, but they cover findings the shipped commits did not, and three directly complete the mechanism-H rework above:

- **Mechanism H (maker→taker conversion), 3 branches:** `maker-conversion-min-margin-fix` (enforce `MIN_OPENING_MARGIN` on conversion), `maker-conversion-quote-leg-fix` (keep the USD leg in the taker delta so the health gate values the full residual), `secure-residual-positions-from-partial-closes` (reclassify + enforce min-margin on residual — on the older `PerpManager.sol` base). Together these are the structural fix `47ca72b` and `C-02-fix` only half-did.
- **Mechanism A/M (unguarded input, manipulable price):** `fix/funding-cap-uses-mark-price` (funding cap off mark, not transient AMM spot; + int88 cap), `fix/backstop-margin-input-bound` (signed margin-input bounds).
- **Mechanism G+L:** `fix/bounded-index-realized-liquidation-fees` (index domain via `MIN/MAX_PRICE_X96`; cap liq fees to realized close value).
- **Mechanism C:** `fix/donation-recapitalization-accounting` (credit `totalMargin` when a donation covers bad debt).
- **Mechanism E:** `fix/aggregate-swap-fee-cap` (aggregate fee cap), `fix/document-utilization-precision` (E6 rounding docs).
- **Mechanism D:** `taker-early-utilization-check` (pre-swap `checkUtilization` on open/adjust).
- **Mechanism F:** `terminal-tick-liveness-fix` (clamp swap sqrt-price to the maker tick band so the pool can't strand at `MAX_TICK`).
- **Mechanism S/R/Q/V:** `fix/deploy-script-module-impls` (real impls), `fix/swap-fee-event-isolation` (R), `fix/perp-token-uri-existence-check` (Q), `fix/preserve-approval-on-self-backstop` (V, rd3-I-03).

## Highest-value regression tests to carry forward

~883 added lines across 17 files; most encode invariants **true at baseline** that survive the restructure. Port even where the fix is superseded.

**Port as-is (behavioral specs):**
- `OpenTaker.t.sol::test_openTaker_AfterIdle_StoresPreSwapEma` (rd1-H-03) — the single most valuable regression in the range; states the checkpoint invariant behaviorally, survives the `checkpoint()` collapse.
- `PerpFactory.t.sol::test_createPerp_DirectPoolInitializeReverts...` — pairs with keeping `6ba93db`; independent of every cluster.
- `AccountBadDebt.t.sol` — 4 of 5 tests are pure specs; invert the 5th (`RevertsOnUint128Overflow` → "does not wrap") once the accumulator widens.
- `LiquidateMaker.t.sol::test_liquidateMaker_PreservesResidualUsdWithoutBadDebt` — states the rd1-H-07 invariant **without** the revert that spawned rd2-H-06. Exactly the right shape.
- `SocializeLoss.t.sol` (from `h-05-fix`) — architecture-independent; port either way.

**Port the invariant, retarget the assertion:**
- `TickCrossingBoundary.t.sol` (160 lines, new) — best-constructed test in the range; setup transfers verbatim, but its fee assertion depends on `6e07e2f` — at baseline assert the `s.ticks[T]` funding-outside flip instead.
- `LpFeeGrowth.t.sol` — rd1-H-04 as an executable spec; drop its coupling to `lastLpFeeGrowthInsideX128`.
- `Admin.t.sol` — port the checkpoint-on-config-change invariant but write it so it does **not** read the outgoing beacon (that requirement spawned rd3-M-12). Its four mocks (`FixedFunding`, `IndexAndEmaFunding`, `FixedFees`, `FixedBeacon`) are reusable infrastructure.
- `AdjustMaker.t.sol` / `AdjustTaker.t.sol` — **add the missing case**: per rd3-C-01 a notional increase at `marginDelta >= 0` must also be gated at initial margin. As written they certify the exact gate that produced the Critical.

**Hold with their parent commit:** `EventData.t.sol` (100% coupled to the new event ABI); `PerpLogicHarness.sol` + the `isHealthy` fuzz test (two halves of `88ac7f1`).
