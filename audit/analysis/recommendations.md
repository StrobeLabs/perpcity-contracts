# Perp City — Findings Recommendations

**Frame of reference: the current repo state (`main`, `1cce104`).** The rollback to the pre-audit
commit `4bbe554` was only an analysis device — a way to see exactly what each remediation changed
and why. Every recommendation below assumes we start from `main`, which already contains all 24
remediation commits. So the verdicts read as actions *on main*:

- **keep** — the fix in `main` is correct; leave it.
- **rework** — the fix in `main` is insufficient or wrong; replace it with the mechanism's structural change.
- **revert** — the change in `main` should be removed (adds nothing, or ratifies behavior the structural fix reverses).
- **add** — a fix that was never merged into `main` and should be brought in.

Each entry is one commit walked in the order the code executes (a position's life), tagged with its
root mechanism (see the atlas Root-causes tab). "Spawned" findings are ones the remediation itself
introduced and that are still live in `main` unless noted.

---

## 1 · Open & adjust — the margin gate

### [B · rework] `c069743` — "h-06 fix" (adjustTaker / adjustMaker initial-margin gate)
**Status in main:** present · **Fixes:** rd1-H-06 (High) · **Spawned:** rd3-C-01 (Critical, open in main)

**What shipped.** Added a persisted `Position.initMarginRatio` and selected the post-adjust health
threshold by the *sign of the margin change*:
```solidity
uint24 refMr = p.marginDelta < 0 ? pos.initMarginRatio : pos.liqMarginRatio;
if (!isHealthy(pos.margin.toInt256() + pnl, val, refMr)) revert MarginRatioTooLow();
```
It closed rd1-H-06 (margin *withdrawals* now held to the initial ratio) and applied the same gate to
the maker→taker conversion path.

**Why it's insufficient.** The gate keys on "are you withdrawing margin?" when the risk question is
"are you increasing exposure?" You can grow `|perpDelta|` or flip side with `marginDelta == 0` and be
checked only against the 5% liquidation ratio instead of the 10% initial ratio. That is rd3-C-01
(Critical): ratchet to ~2× notional with no incremental collateral, self-liquidate the
undercollateralized leg atomically ($27 → $29.76, $4.73 bad debt, loopable).

**Recommendation (from main).** Replace the gate with mechanism B's structural change:
1. Key the tier on the **exposure delta** — require the initial ratio whenever `|perpDelta|`
   increases or the position flips side; maintenance ratio only for genuinely risk-reducing changes.
2. **Read ratios live** from `modules.marginRatios`; **revert** the persisted `initMarginRatio`
   storage this commit added (it strands old positions on stale tiers — mechanism X).
3. Check against **fully-settled** post-action equity (funding, util/swap fees, post-swap mark) —
   where B meets mechanism A.
Also apply to the maker→taker conversion branch (neighbouring mechanism H).

---

## 2 · Funding & accrual (lazy accrual + boundary checkpointing)

*Lazy accrual: state settles only on `touch` (any trade/adjust/liq), over `dt = now − lastTouch` at
one price/rate. Iron rule — a regime change inside that interval must checkpoint at the boundary.*

### [J · rework] `08e2efb` — "h-03 fix" (EMA settled at the post-swap price)
**Status in main:** present · **Fixes:** rd1-H-03 (High) · **Spawned:** none

`accrue()` computed the correct pre-swap EMA into `snap.emas` but discarded it; `refreshRatesAndEmas`
recomputed over the same full `dt` at the *post-swap* price. Long idle → `alpha→0` → one swap snaps the
stored EMA onto the just-executed price (idle 24h at \$100, swap to \$150 ⇒ EMA≈\$150). Feeds mark,
funding, price bounds ⇒ manipulable.

**What shipped:** compute the EMA once (pre-swap) and thread it as a new 6th `newEmas` arg into
`refreshRatesAndEmas` at all seven call sites. Right rule, fragile plumbing — miss one site and the
bug returns.

### [J · rework] `89699b5` — "m-05 fix" (module/beacon swaps didn't checkpoint) 
**Status in main:** present · **Fixes:** rd1-M-05 + rd1-M-15 (Medium) · **Spawned:** rd3-M-12 (Medium DoS, open)

Setters replaced a module without accruing against the old one first, so the next accrual applied the
new module/beacon retroactively over the whole idle interval. Fix: each setter now
`accrue → swap module → refreshRatesAndEmas`. But `accrue()` reads the *outgoing* beacon's `index()`,
so a broken old beacon (`index()` reverts/overflows) reverts accrual — freezing trading *and* the
migration that would replace it (rd3-M-12).

**Recommendation (from main).** Fold both into mechanism J's single **`checkpoint()`** seam that every
boundary (price-moving swap *and* rate/oracle/module/config change) calls first:
- Replace h-03's threaded `newEmas` arg with the checkpoint (accrue writes `s.emas` at pre-swap price;
  downstream continues) — removes the 7-call-site footgun.
- Make the checkpoint **tolerate a dead outgoing beacon** (try/catch + last-known fallback) so
  migration can't be bricked — J meets mechanism N (unblockable fallback) and G (oracle liveness).
  Decentralization-aligned: the market stays recoverable with no trusted intervention.

---

## 3 · Liquidation, conversion & the tick engine

### [H · rework] `47ca72b` — "h-07 fix" (maker liquidation valuation)
**Status in main:** present · **Fixes:** rd1-H-07 (High) · **Spawned:** rd2-H-06 (High, open)

Original code booked bad debt on `equity = netMargin + amount1()` — the USD leg only — ignoring the
residual perp `amount0` the owner keeps as a converted taker, so you could socialize the USD loss via
insurance while retaining the profitable perp (rd1-H-07). The fix moved `accountBadDebt` to the close
branch only and replaced valuation on the convert branch with `if (netMargin < 0) revert NegativeMargin()`.
That made a fee-insolvent maker with residual perp **un-liquidatable** (rd2-H-06): the permissionless
liquidation/bad-debt path reverts, leaving only the voluntary backstop.

**Recommendation (from main).** Rework per mechanism H: the maker→taker conversion branch must settle
**total** equity (mark-valued residual `amount0` + `amount1` + funding + fees) and route insolvency
through `accountBadDebt` at conversion — never revert on negative fee-margin alone — and enforce
`MIN_OPENING_MARGIN`/initial margin on the converted taker (neighbour of B). Keeps liquidation
permissionless (decentralization-aligned).

### [F · keep] `d04fdd6` — "h-02 fix" (tick-replay boundary) — the best fix in the set
**Status in main:** present · **Fixes:** rd2-C-01 (Critical, mislabeled "h-02") · **Spawned:** none

Perp City replays V4 tick crossings after each swap to flip per-tick outside-growth accumulators
(`lpFeeGrowthOutsideX128`, `cumlFundingOppX96`). For zero-for-one the replay started at `snap.tick − 1`,
skipping the current initialized boundary that the real swap crosses — leaving outside-growth stale and
misallocating LP fees / breaking maker settlement. The fix crosses the current boundary, at the root of
the engine. Reproduced by PoC.

**Recommendation (from main).** **Keep** — correct, no new surface, closes a Critical. Carry its
regression tests (the engine is subtle). Note the sibling dust-maker finding rd2-C-02 in the same engine
is *not* fixed in main (see never-merged `C-02-fix`).

---

## 4 · Never-merged fixes for still-open findings (add to main)

*Both branches branch off `main` (1cce104) and were never merged; each is a small stack carrying its
named fix plus others (m-04 `unregisterModule`, i-04/05/06, real funding/price-impact modules).*

### [F · add + complete] `979fdb3` ("c-02 fix") — dust-maker hiding
**Status in main:** absent (never merged) · **Fixes:** rd2-C-02 (Critical, open) · reproduced

Dust liquidity (`liquidity==1`) keeps a position in the maker branch; `valPnl` counts only remaining
liquidity in the denominator and OI isn't updated, so residual directional perp hides from margin +
OI while collateral is withdrawn. The fix adds `residualPerps` into `posVal` (option 2 — value the
residual in maker health). Correct but partial: it does **not** force conversion / `updateOpenInterest`
(option 1), so OI stays understated. **Add** the health-denominator change and complete mechanism F —
force maker→taker conversion on material residual (where F meets H).

### [C · add] `1190e11` ("h-05 fix") — socialization claim base
**Status in main:** absent (never merged) · **Fixes:** rd2-H-05 (High, open) · reproduced

Uninsured bad debt records `badDebt` but never adds the unpaid claim to `totalMargin`, yet haircuts
divide by `totalMargin` — so later honest exits are over-haircut. One-line fix: haircut against
`totalMargin + badDebt` (`claimBase = margin + debt`). Clean, trust-neutral. **Add** it, plus the
post-bad-debt conservation invariant (our solvency harness already checks this shape).

---

## 5 · Fees (LP-fee attribution, fee basis, cost-inclusive eligibility)

### [E · rework] `6e07e2f` — "internal fee accounting" (LP-fee attribution)
**Status in main:** present · **Fixes:** rd1-H-04 (High) · **Spawned:** rd3-M-10, rd3-L-13, rd3-I-17 (open)

Pool has zero native V4 fee; Perp charges LP fee itself. Old path: swap, then `donate(lpFeeAmt)` — but
V4 `donate()` credits *post-swap* active liquidity, so fees crossing several maker ranges all land on
whoever is active at the end. Fix switches to internal per-tick LP-fee-growth accrual
(`lpFeeGrowthOutsideX128`, `makerLpFeesAccrued`, `crossTicksAndAccrueLpFees`) attributing fees per
segment — right model. But it re-walks the tick bitmap and **re-derives per-segment volume**
independently of the executed swap, so divergences spawned three round-3 findings.

**Recommendation (from main).** Keep the internal-accrual direction (the broken `donate()` is gone);
rework per E to **reuse the swap's own per-step amounts** instead of a second re-derivation.

### [E · keep] `3924ed2` — "m-16" (liq fee used post-liquidation price)
Sized liq fee from post-swap mark; fix uses pre-action `snap.markPrice`. Keep the principle (its lines
are rewritten by `5756aa1`, so don't cherry-pick the raw hunk).

### [E/L · rework] `5756aa1` — "m-08" (liq fee excluded from eligibility)
**Spawned:** rd3-M-05, rd2-I-18 (open). Made eligibility fee-inclusive (`equityBefore − liqFeeAmt`) but
only for `liquidate*`, not `backstop*`. Rework per L: fold **all** mandatory settlement costs (liq fee +
close swap fees) into eligibility **uniformly across liquidate and backstop**.

### [E · keep] `88ac7f1` — "l-08" (health check adds one to posVal)
`isHealthy` divided by `posVal + 1` (downward bias); fix guards only the zero case. Keep; carry fuzz harness.

---

## 6 · Oracle / config / misc

### [G · rework] `ee618bd` — "l-12" (rd1-L-12 Beacon index downcast unchecked)
Unchecked `uint128(beacon.index())` truncates silently; fix uses checked `.toUint128()`. One call site
only, and a bare revert turns a bad index into a DoS. Rework per G: single `readIndex()` seam that
validates the index against the AMM/consumer domain and downcasts once, fail-safe.

### [A · rework] `5c5af96` — "m-06" (rd1-M-06 Missing check in liquidation) · Spawned rd3-I-22
Adds a post-action `healthImproved(before, after)` invariant on partial maker liquidation — right
mechanism-A guard — but compares E6-floored ratios, rejecting atom-scale liquidations (rd3-I-22).
Rework: keep the invariant, compare exactly (cross-multiply).

### [M · rework] `9b362ad` — "l-01" (rd2-L-01 Bad debt can wrap uint128)
Makes `badDebt +=` checked (reverts at ceiling vs silent wrap). Correct interim; mechanism M's fix is
to widen the field to uint256 + checked wide arithmetic. Keep as 6-line interim.

### [T · keep] `6ba93db` — "m-12" (rd1-M-12 Predicted V4 pools can be pre-initialized)
Adds a `beforeInitialize` hook restricting pool init to the factory. Keep — root fix, anti-grief,
factory stays permissionless (decentralization-neutral).

### [S · rework] `c603d7d` — "l-03" (rd1-L-03 Hardcoded chain addresses)
Relocates POOL_MANAGER/USDC to an overridable config file — still compile-time constants. Rework per S:
pass per-chain addresses as constructor immutables (decentralization-aligned, no admin setter).

---

## 7 · Keep, events, and the drops (comments/code-motion)

*Dropping a comments-only commit ≠ dropping the finding — the underlying findings are real and their
correct fixes are the structural mechanisms, several decentralization-aligned.*

### [— · keep] `9319f9c` — agentic CI workflow
No contract surface. Keep as-is.

### [R · rework] `7d79225` — emit owner + amount deltas (product, ABI-breaking)
No finding. Fold into mechanism R's single-emit-site refactor (emit once, after state finalized);
coordinate the ABI change with event consumers.

### [N · revert-comment + implement] `4993a1a` — "m-11" (rd1-M-11 Blacklisted users not liquidatable)
Comments-only; ratifies liquidation-can-revert. Drop the comment; implement N (isolate owner payout
with try/catch + escrow, unblockable liquidation fallback). Decentralization-aligned.

### [P · revert-comment + implement] `1d3cc6c` — "timelock" (rd1-L-05 Timelock defaults to zero) ⚑
The one decentralization flag. Ratifies a zero-delay timelock (same-block risk-critical admin swaps).
Drop the comment; implement P (nonzero min delay + expiry + owner-epoch).

### [K · revert-comment + implement] `a20db7d` — "l-09" (rd1-L-09 Liquidation fees socialized during bad debt)
Comment accepting liquidator-reward haircut. Drop; implement K (exempt liquidator-reward payouts from
the socialization waterfall).

### [E · drop] `e33e801` — "l-07" (rd1-L-07 Signed fixed-point rounds toward zero)
NatSpec declaring round-toward-zero intentional. Accepted/informational — drop, but verify no
value-leaking rounding depends on the direction.

### [— · drop] `3f25c9b` — library split (EIP-170 bytecode size)
Pure code motion (~245 lines out of PerpLogic). The rework restructures this code; re-solve bytecode
size after the rework rather than carrying this split forward.

---

## Summary of the shape

The shipped fixes skew toward **point-patches and comments-that-ratify**; the genuinely structural
work (A/B/C/D/H/J/K/L) is half-done in `main` or was never merged. Several *correct* fixes **increase**
permissionlessness (unblockable liquidation N, no zero-delay timelock P, protected liquidator rewards
K), not reduce it. Highest-value carry-forward tests: the AccountBadDebt specs (`9b362ad`), the
pre-action-mark liq-fee test (`3924ed2`), and the `isHealthy` fuzz harness (`88ac7f1`).
