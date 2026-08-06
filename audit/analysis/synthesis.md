# Synthesis: What the Audit Actually Said, and What To Do

Input to the architecture rework. Derived from `taxonomy.md` (203 findings classified),
`feature-audit.md` (feature necessity), `remediation-review.md` (24 commits dispositioned),
and `new-findings.md` (7 defects the audit missed).

---

## The three things that matter most

**1. The findings concentrate far more than the count suggests.** 203 raw findings reduce to
**123 real work items** in **18 clusters**, and the top 6 clusters cover 64 of them. This was
never 203 problems; it was roughly a dozen architectural decisions, each generating findings
until it was addressed at the root.

**2. Point-fixing demonstrably manufactured severity.** Round 1 found zero criticals. Both
remediation rounds found two each. The clearest instance: commit `c069743` fixed the High
`rd1-H-06` by gating on the sign of `marginDelta`, and round 3 filed that exact line as the
Critical `rd3-C-01`. Six of 21 content commits spawned later findings; five more are
documentation-only patches asserting the audited behavior was intentional, four of which now
contradict their own cluster's structural fix.

**3. The rollback does not shrink the list — and that is fine.** 155 of 195 unique findings
are pre-existing at `4bbe554`. The rollback buys a clean substrate free of the remediation
scar tissue, not a shorter backlog. Plan accordingly: this is a redesign, not a cleanup.

---

## Immediate actions (before any architectural work)

These are small, verified, and independent of every design decision below.

| # | Action | Fixes | Size |
|---|---|---|---|
| 1 | Route `adjustMaker`/`adjustTaker` withdrawals to the position owner, not `msg.sender` (`PerpLogic.sol:182, 227, 435, 453`) | **NF-01 (High, audit missed)** | ~4 lines |
| 2 | Recover `origin/h-05-fix` — socialization denominator `margin` → `margin + debt` (`PerpLogic.sol:846`) | **rd2-H-05 (High)** | 3 lines + 66-line test |
| 3 | Recover `origin/C-02-fix` — residual perps in the health denominator (`PerpLogic.sol:886`) | **rd2-C-02 (Critical)**, partial | see note |
| 4 | Assert `PerpGuardHook`'s own permission bits in its constructor | **NF-05** | 1 line |
| 5 | Lock the `AccountingToken` implementation (`constructor() { isInitialized = true; }`) | **NF-06** | 1 line |
| 6 | Guard the unconditional donate unlock with `if (sr.lpFeeAmt != 0)` (`PerpLogic.sol:697`) | **NF-07** | 1 line |
| 7 | Initialize `timelock` to a nonzero floor in the `Perp` constructor | **rd1-L-05** | 1 line |

**Two Criticals-worth of real work is sitting unmerged on `origin/C-02-fix` and
`origin/h-05-fix`.** Both fix findings fully open at the baseline; neither ever landed. This
is the single most surprising result of the review. Note that `C-02-fix` fixes only the
health-denominator half of `rd2-C-02` — the OI/utilization half needs the classification
restructure below, so treat it as an ingredient, not a closure.

**`origin/agentic-audit-fixes` is obsolete** — its merge-base predates the baseline and every
change on it is already in the tree. Safe to delete.

---

## Ranked architectural changes

Ordered by findings mitigated per unit of risk. Each is a single decision, not a patch.

### A. Harden the module seam in three tiers (27 findings)
Keep the pluggable-module architecture — the goals behind it (iterate post-audit, audit a new
module alone) are sound and achievable. What is missing is a seam that bounds what a module
can do, which is precisely what makes per-module audits possible.

Of 123 in-scope findings, **27 are seam-attributable: 14 `seam-contract` and 13
`seam-lifecycle`.** Crucially, **none is a Critical**, and 12 of the 25 Critical/High findings
are `consumer-internal` — PerpLogic ordering and accounting a perfect seam leaves untouched.
So do this work, but do not let it displace B, C, E, G or H.

The 14 `seam-contract` findings are all cases of a module being allowed to hold a *degenerate
config* that PerpLogic consumes unbounded — never a module returning a wrong value. That makes
the fix range-checking rather than behavior validation.

- **Tier 1 — beacon and pricing (all 3 seam-contract Highs).** A `readIndex()` seam with
  try/catch, staleness bound, `[minIndex, maxIndex]` clamp, checked cast, and reduce-only
  fallback; plus a mark-versus-executable divergence bound. Closes `rd1-H-10`, `rd3-H-02`,
  `rd3-H-09`, `rd3-M-02b`, `rd1-L-12`, `rd2-L-14`. Overlaps change F — do them as one.
- **Tier 2 — fees, funding, margin ratios (nothing above Low).** Constructor/setter range
  checks: aggregate fees ≤ 1e6 *including `protocolFee`*, `liqFee` capped, `0 < backstop <
  liq < init`, `|funding|` clamped, price-impact width bounded. Read ratios live rather than
  snapshotting them onto `Position`.
- **Tier 3 — lifecycle (13 findings, 1 High).** Accrue-before-swap in the six setters, nonzero
  timelock floor, expiry and `onlyOwner` on queued actions, address validation, and
  factory-side validation of the assembled module set (`rd3-H-04`).

Two prerequisites that are nearly free: **move the module implementations back into `src/`**
(`4bbe554` renamed them into `test/mocks/`, which is why the mark-price function escaped three
audit rounds — NF-03), and **resolve `ModuleRegistry` to enforced-with-revoke or deleted, not
advisory.**

`IPricing` warrants a stricter change process than the others even while staying pluggable:
iterating on mark price is legitimate research, but the same function decides every
liquidation, so swapping it is never an isolated change.

### B. Single settlement waterfall (13 findings, 5 High)
Route every inflow and outflow — position payouts, liquidation rewards, protocol/creator/
insurance claims, `donate()` — through one `settle()` with a fixed order (realize loss →
insurance → badDebt → haircut) against a denominator that includes unpaid claims. Recognize
counterparty losses before paying winners.

Largest cluster. Action #2 above is one line of this change, already written.

### C. Unify accrual into one `checkpoint()` (10 findings)
Collapse `accrue()` + `refreshRatesAndEmas()` into a single checkpoint that settles over `dt`
at interval-start rates and writes the new observation as the next interval's start — never
recomputing an EMA over a consumed `dt`. Standardize every entry point on
validate → checkpoint → act → observe.

Commit `08e2efb` already established the core rule correctly; re-implement it as the collapse
rather than as a threaded parameter. Sequence **after** change F so `setBeacon` accrues
against a cached index rather than the dying beacon — that ordering error is what made
`89699b5` spawn `rd3-M-12`.

### D. Widen accumulators (12 findings)
Widen `totalMargin`, `badDebt`, `s.cap`, the FeeFund buckets and `Position.margin` to
256-bit, delete the surrounding `unchecked` blocks, and validate once at the storage
boundary. Mechanical, low-risk, and a prerequisite for change B's `margin + debt` denominator
to be safe.

### E. Risk price distinct from mark price (6 findings, 1 Critical)
Introduce a `riskPrice()` used by every risk decision — health gates, liquidation-fee sizing,
utilization-fee scaling — that is a pure function of time-weighted state: index EMA plus a
capped time-weighted AMM premium. Make `calcEmas` refuse a fresh spot when `dt == 0` via an
explicit `lastObservedAt`.

Closes `rd3-C-02`. Note the current production mark price puts 50% weight on live
manipulable spot, so this and change A are entangled — do them together.

### F. One `readIndex()` oracle seam (6 findings)
Route all beacon reads through a single seam with try/catch, a staleness bound, a
`[minIndex, maxIndex]` clamp and a checked cast; on failure return the last accepted index
and flip to reduce-only. `setBeacon` accrues against the cached value so a dead beacon can
always be swapped out.

### G. Classify by exposure, not liquidity (5 findings, 1 Critical)
Run `updateOpenInterest` and taker margin accounting on `pos.delta.amount0()` continuously
regardless of `maker.liquidity`; route maker→taker conversion through the same gate as
`openTaker`. Closes the second half of `rd2-C-02`.

### H. Direction-aware margin gate (5 findings, 1 Critical)
Replace the post-hoc `isHealthy(..., pos.liqMarginRatio)` with a gate keyed on **exposure
delta**: require freshly-read `initMarginRatio` for any risk-increasing edit, non-worsening
health for risk-reducing edits. Stop persisting ratios on `Position`.

This is the direct correction of the `c069743` mistake that produced `rd3-C-01`. When
porting the associated tests, **add the missing case**: a notional increase at
`marginDelta >= 0` must also be gated at initial margin — the existing tests would certify
the very bug that was filed as Critical.

### I. Authoritative single traversal (3 findings, 1 Critical)
Collect per-segment crossing data inside `Perp.unlockCallback` and use that one record for
both funding checkpoints and LP-fee attribution, with a bounded crossing count.

Closes `rd2-C-01` and `rd1-H-04`. The merged `d04fdd6` fix is **the highest-priority
re-apply** — but only its `tick = startingTick` half ports 1:1 to the baseline; the
`<` → `<=` break half was derived against a loop that no longer exists and needs its own
regression test.

### Lower priority
Rounding-direction convention at the `SignedFixedPointMathLib` seam (9); pull-based payouts
replacing push transfers (4-6); `settlementQuote()` for liquidation eligibility (8);
single-emit-site event refactor (8, ABI-breaking — coordinate with indexers).

---

## Feature decisions

**Keep and harden:** the five pluggable modules, per the three tiers in change A. Move their
implementations back into `src/`.

**Decide, don't defer:** `ModuleRegistry` goes enforced-with-revoke or deleted. The question
that settles it is whether third parties will ever author modules for markets you don't
control. Advisory approval is the one option to rule out — it implies a guarantee nothing
enforces.

**Replace:** the homegrown timelock, with an off-the-shelf `TimelockController`. It is never
initialized (so the delay is zero), its setters carry no `onlyOwner`, and queued actions never
expire — `rd1-L-05`, `rd3-L-09` and `rd2-I-05` vanish as a class rather than one patch each.

**Keep:** ERC721 positions — the hypothesis is not supported. It is ~3% of core code, drew 4
Info/Low findings, and removing it churns the liquidation and backstop paths that carry 25.
Fix the authorization semantics instead (action #1). Also keep `PerpGuardHook`,
`AccountingToken` and the two-token design — all three are load-bearing and structurally
sound.

**On per-module audits:** 8 findings are `module-internal` — the class an isolated audit would
catch — and 3 of those are High, all inside the pricing and price-impact modules. So the
isolated-audit goal has real value for the modules with genuine logic. It has little for
`IFees`, `IFunding` and `IMarginRatios`, which are constants and a one-line formula; keeping
those pluggable buys operational optionality, not audit isolation. Worth being clear about
which benefit you are buying where.

---

## Test strategy

The ~883 lines of regression tests from the remediation range are the highest-value artifact
in it — most encode invariants true at baseline that survive the restructure. Port them
**before** the rework, as red tests where necessary, per the detailed list in
`remediation-review.md`. `OpenTaker.t.sol::test_openTaker_AfterIdle_StoresPreSwapEma` is the
single most valuable one; `TickCrossingBoundary.t.sol` has the best-constructed setup harness
and transfers verbatim once its assertion is retargeted to the funding accumulators.

Then close the coverage hole the audit left: no `test/unit/perp-guard-hook/` directory
exists, nothing exercises the guard's revert path, and no invariant asserts the
accounting-token custody identity.

---

## Suggested order of operations

1. **Immediate actions 1-7** — small, verified, independent.
2. **Port the surviving regression tests** as red tests, establishing the invariant baseline.
3. **Change D (widen accumulators)** — mechanical, unblocks B.
4. **Changes A + E + F together** — tier-1 seam hardening, the risk-price split and the
   `readIndex()` oracle seam are one surface; the mark-price function is entangled with all
   three. Move the module implementations into `src/` first so the work lands in scope.
5. **Change C (accrual collapse)** — must follow F, because `setBeacon` needs to accrue
   against the cached index. Getting this order backwards is what made `89699b5` spawn
   `rd3-M-12`.
6. **Change B**, then **G + H** (both touch the maker/taker gate), then **I**.
7. Tier-2 and tier-3 module work — range-checked config and the lifecycle fixes. Cheap and
   independent, so it can slot in wherever there is slack.
8. Lower-priority items, then re-engage Guardian on the restructured code.

Re-engaging before the top of this list is done would repeat the pattern that produced
rounds 2 and 3.

---

## Caveats

- **8 duplicate pairs** were merged; cluster counts are deduped, but severity-weighted
  numbers still reflect Guardian's original severity assignments, which drifted between
  rounds (`d04fdd6`'s finding was an H when fixed and a C when exported).
- **73 findings carry no location and ~33 more say only "GLOBAL"**, so the informational
  tail's cluster assignments rest on prose reading rather than code confirmation. The
  Critical/High perpcity calls were individually verified; the Low/Info beacon tail was not.
- **63 beacon-internal findings were excluded by decision**, not by analysis. They are
  labelled in `findings.csv`, not deleted — if the beacons pin moves, revisit `beacon-seam`
  classifications in particular.
- The beacons submodule was audited at a **later commit than this baseline pins**
  (`97772b5`), so a few rd1 beacon findings reference code not present here.
