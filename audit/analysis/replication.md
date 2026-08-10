# Replication of the Critical/High corpus

**Result: 22 of 25 in-scope Critical/High findings reproduce as deterministic Foundry PoCs at the
pre-audit baseline (`4bbe554`).** The three that did not reproduce were all pre-flagged by their
authoring agent as needing execution-time economic tuning — they are PoC-calibration gaps, not
evidence the underlying bug is absent.

## Method

An 8-agent workflow (`replicate-findings`, one agent per execution region) read each finding's
markdown body and the region's source, then authored one minimal `test_<uid>` per finding under
`audit/harness/repro/`, each written to **pass iff the vulnerability is present** (it asserts the
bad outcome — value extracted, invariant violated, healthy position seized, margin check bypassed).
A single verification pass then compiled all eight files together and ran them. Run it yourself:

```
FOUNDRY_PROFILE=adversarial forge test --match-path 'audit/harness/repro/*' -vv
```

Per-finding outcomes and the authored mechanism strings are in `repro_results.json`. This harness
is opt-in (separate `adversarial` profile) so the default green suite still means "no regressions."

## The corpus collapses to seven root mechanisms

The headline is not the count — it is that 25 separately-numbered findings reduce to a handful of
distinct root causes. One mechanism dominates.

| # | Root mechanism | Findings | Repro | Regions spanned |
|---|----------------|:--------:|:-----:|-----------------|
| **A** | **A manipulable or transient price is used in a risk gate, or a state-changing action carries no price bound** | 9 | 7/9 | accrual, solvency, positions, amm-settlement |
| B | An initial-margin check is performed against the *liquidation* ratio instead of the initial-margin ratio | 2 | 2/2 | positions |
| C | Settlement updates one ledger but not its pair, so `totalMargin`/`badDebt`/`insurance` drift from real USDC | 4 | 4/4 | solvency |
| D | Capacity / price-impact accounting uses a basis that diverges from executable liquidity | 4 | 4/4 | capacity |
| E | Fee-model, rounding, or config edge (post-swap fee basis, low-fee self-liquidation, one-wei floor) | 3 | 3/3 | fees, amm-settlement |
| F | Tick-replay and dust-maker accounting | 2 | 1/2 | tick-funding |
| G | Oracle liveness — stale beacon price accepted with no freshness check | 1 | 1/1 | accrual |

### Mechanism A is the spine of the whole board

Nine of the 25 Critical/High findings — across four different regions and all three audit rounds —
are the same underlying defect wearing different finding numbers: **a risk decision reads an
instantaneous or manipulable price.**

- `rd1-H-03` — `refreshRatesAndEmas` recomputes the stored EMA over the idle window using the *post-swap* price.
- `rd3-C-02` — same-block accrual (`dt==0`) freezes the EMAs while mark takes 50% live AMM weight → atomic self-liquidation.
- `rd3-H-07` — a beacon index jump makes transient mark PnL count toward the initial-margin check.
- `rd3-H-02` — a relayer applies an extreme report over a full elapsed EMA interval, snapping the index EMA → wrongful backstop.
- `rd3-H-01` — no position action accepts a mark/beacon bound or deadline.
- `rd3-H-05` — price-impact bounds each post-trade price only against the AMM's own EMA, enabling a ratchet.
- `rd2-H-03` — taker liquidation close carries no victim-side quote bound → sandwichable.
- `rd2-H-01`* — backstop eligibility gates on live spot mark.
- `rd3-H-09`* — liquidation eligibility gates on the lagging blended mark while positions settle against the AMM.

(* = the two mechanism-A findings that did not reproduce first-pass; both are calibration gaps, below.)

**Implication for the rework:** a single structural change — route every risk decision (margin
gate, liquidation/backstop eligibility, capacity) through one manipulation-resistant price, and add
mark-price bounds + deadlines to every state-changing action — neutralizes most of mechanism A at
once. This is the concrete "one change collapses a cluster" the region model predicted, now
confirmed by running the exploits. Mechanisms B and C are similarly single-fix: B is "use the
initial-margin ratio at the initial-margin site," C is "update the paired ledger in the same
settlement step."

## The three non-reproductions (all calibration gaps, not absences)

| Finding | Mechanism | Why the PoC didn't fire | Status |
|---------|-----------|-------------------------|--------|
| `rd2-C-02` | F — dust maker hides exposure | Setup reverted `LongUtilizationExceeded()` before reaching the dust state; the opening sequence over-filled capacity. | Needs setup re-tuning |
| `rd2-H-01` | A — spot-mark backstop seizes healthy | The victim's health must sit *just above* the 2% backstop threshold at honest spot; the chosen funding-drain magnitude didn't land it in that band. | Needs threshold tuning |
| `rd3-H-09` | A — mark-AMM divergence hides insolvency | Driving the position to true AMM-insolvency needs a >10%/swap move that the price-impact band forbids in a single-swap PoC; needs a multi-swap ratchet. | Needs multi-step PoC |

None of the three contradicts the finding; each is a PoC that couldn't be tuned precisely without
executing (the agents authored blind, by design, to avoid concurrent-compile races). They are the
first candidates for a second, execution-in-the-loop tuning pass.

## One caveat on a reproduction

`rd3-H-08` (one-wei mark floor) passes, but its author noted the floor lives in the *production*
`Pricing` module while tests use the `test/mocks` Pricing. The PASS should be confirmed against the
production pricing path before it is treated as a hard reproduction.
