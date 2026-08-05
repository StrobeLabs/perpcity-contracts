# Remediation Review

Disposition of every commit in `4bbe554..main` (`1cce104`), plus the unmerged fix branches.
24 commits, of which 3 are empty merge commits — 21 content commits below.

Commit-to-finding mapping was done by **content**, not by ID. Finding IDs are not unique
across rounds, and some shifted between when a fix was written and the final board export:
the commit `d04fdd6` "h-02 fix" actually addresses the finding now filed as **rd2-C-01**,
which is a Critical, not any H-02.

Dispositions: `re-apply` (cherry-pick as-is) · `re-implement` (finding is real, fix should be
redone inside the new architecture) · `obsolete` (subsumed by a cluster's structural change,
or documents behavior the rework removes) · `superseded`.

---

## The headline: point-fixing manufactured a Critical

`c069743` ("h-06 fix") remediated **rd1-H-06** (High — `adjustTaker` lets a user withdraw
margin past the initial-margin cap) by adding a persisted `Position.initMarginRatio` and
gating on the **sign of `marginDelta`**:

```solidity
uint24 refMr = p.marginDelta < 0 ? pos.initMarginRatio : pos.liqMarginRatio;
```

Round 3 then filed **rd3-C-01 (Critical)** — "Exposure increases bypass the initial margin
requirement" — which describes that line verbatim. Gating on the sign of the *margin* delta
means a position that increases *notional* while adding zero or positive margin is checked
only against the liquidation ratio. The fix for a High produced a Critical.

It also runs against its own cluster's structural change on two of three counts: key the gate
on **exposure delta** rather than `marginDelta` sign, read `initMarginRatio` **live** from
`modules.marginRatios`, and **stop persisting** ratios on `Position` — this commit persists
one more. Disposition: **re-implement**.

The same pattern repeats. `47ca72b` (h-07) stopped insurance being spent on solvent
positions but substituted `revert NegativeMargin()` for valuation, turning an
insurance-overpay bug into the un-liquidatable-position bug filed as **rd2-H-06 (High)**.
`6e07e2f` (internal fee accounting) replaced the single post-swap `donate()` with a second
independent bitmap re-walk, spawning **rd3-M-10**, **rd3-L-13** and **rd3-I-17**. `5756aa1`
(m-08) applied a fee-inclusive liquidation predicate to `liquidate*` but not to `backstop*`,
and that asymmetry alone became **rd3-M-05** and **rd2-I-18**.

Of the 21 content commits, **6 spawned later findings**. Five commits are documentation-only
patches that assert the audited behavior is intentional — and four of those now contradict
the structural change their own cluster calls for.

---

## Two Criticals-worth of real fixes were never merged

The most actionable result of this review. Both branches are based off `main`, both fix
findings that are **fully open at the baseline**, and neither ever landed.

### `origin/C-02-fix` → fixes **rd2-C-02 (Critical)**

Adds a `residualPerps` term so directional perp balance not covered by remaining range
liquidity enters the health denominator.

Confirmed open at baseline: `src/libraries/PerpLogic.sol:880-890` computes `residualVal` but
then sets `posVal = liquidityVal` — the residual is used only for `unrealizedPnl`, never for
the health denominator. `adjustMaker` still branches on `maker.liquidity != 0`, with
conversion, taker ratios and `updateOpenInterest` confined to the else-branch.

**Disposition: re-implement.** It fixes only the health-denominator half. The OI/utilization
half — the cluster's actual structural change, running `updateOpenInterest` continuously on
`pos.delta.amount0()` regardless of `maker.liquidity` — is untouched, so rd3-M-21's
utilization-fee evasion survives this branch. The `zeroFloorSub` residual formula is a usable
ingredient; the classification restructure is the real fix.

### `origin/h-05-fix` → fixes **rd2-H-05 (High)**

Changes the socialization haircut denominator in `socializeLoss` from `margin` to
`margin + debt`.

Confirmed open at baseline, verbatim — `src/libraries/PerpLogic.sol:846`:
```solidity
uint256 fee = debt >= margin ? originalAmt : originalAmt.fullMulDivUp(debt, margin);
```

**Disposition: re-implement, or re-apply the 3-line hunk as an interim.** This is verbatim
the *shared-pool settlement* cluster's structural change ("against a denominator that
includes unpaid claims") in one line, and it removes a discontinuous saturation cliff at
`debt == margin`. Caveat: `margin + debt` needs the accumulator-width widening to be safe
under `unchecked`. Its 66-line `SocializeLoss.t.sol` is architecture-independent — port it
either way.

### `origin/agentic-audit-fixes` → **obsolete, safe to delete**

Not unlanded work. Its merge-base `83d90ae` is an ancestor of the baseline, and every change
on it is already in the baseline tree (delta-sign fix at `PerpLogic.sol:420/:487`, salt param
at `PerpFactory.sol:50/:60-61`, `AccountingToken.sol:27` interface inheritance). No
cherry-pick candidates.

---

## Commit dispositions

| sha | subject | finding(s) | verdict | disposition |
|---|---|---|---|---|
| `9319f9c` | agentic audit workflow | none (CI) | n/a | **re-apply** |
| `4993a1a` | m-11 fix | rd1-M-11 | comments only | **obsolete** — cluster replaces push transfers with pull-based `claimable[]` |
| `ee618bd` | l-12 fix | rd1-L-12 | point patch | **re-implement** — checked cast belongs inside the `readIndex()` seam; standalone it converts corruption into DoS |
| `a20db7d` | l-09 fix | rd1-L-09 | comments only | **obsolete** |
| `88ac7f1` | l-08 fix | rd1-L-08 | **principled** | **re-apply** — removes downward bias in `isHealthy`; carry its fuzz harness |
| `1d3cc6c` | timelock comment | rd1-L-05 | comments only | **obsolete** — asserts zero default is intentional; cluster requires a nonzero floor |
| `3924ed2` | m-16 fix | rd1-M-16 | narrow | **re-implement** — textually absorbed by `5756aa1`, not independently cherry-pickable |
| `e33e801` | sFullMulDiv docs | rd1-L-07 | natspec only; explicitly declines the fix | **obsolete** |
| `08e2efb` | h-03 fix | rd1-H-03 | **principled** | **re-implement** — right rule, but as `checkpoint()` not a 6th threaded arg |
| `6ba93db` | m-12 fix | rd1-M-12 | **principled** | **re-apply** — closes pool pre-initialization at the root |
| `c069743` | h-06 fix | rd1-H-06 | **point patch** | **re-implement** — spawned rd3-C-01 (Critical) |
| `89699b5` | m-05 fix | rd1-M-05, rd1-M-15 | principled intent, flawed impl | **re-implement** — accrues through the *outgoing* beacon; spawned rd3-M-12 |
| `5c5af96` | m-06 fix | rd1-M-06 | right shape, wrong precision | **re-implement** — E6-floored comparison spawned rd3-I-22 |
| `5756aa1` | m-08 fix | rd1-M-08 (+rd1-M-16) | point patch, asymmetric | **re-implement** — spawned rd3-M-05, rd2-I-18 |
| `47ca72b` | h-07 fix | rd1-H-07 | **point patch** | **re-implement** — spawned rd2-H-06 (High) |
| `c603d7d` | l-03 fix | rd1-L-03 | point patch | **re-implement** — cluster wants constructor immutables, not relocated constants |
| `6e07e2f` | internal fee accounting | rd1-H-04 | **point patch, large** | **re-implement** — spawned rd3-M-10, rd3-L-13, rd3-I-17 |
| `3f25c9b` | library split | none (EIP-170) | code motion | **obsolete** — relocates code the tick cluster deletes; re-solve size after |
| `d04fdd6` | "h-02 fix" | **rd2-C-01 (Critical)** | **principled** | **re-apply (adapted) — highest priority** |
| `9b362ad` | l-01 fix | rd2-L-01 | half-principled | **obsolete** if widening lands; **re-apply** as 6-line interim |
| `7d79225` | owner+amounts in events | none (issue #192) | product-driven | **re-implement** — fold into the single-emit-site refactor; ABI-breaking |

**`d04fdd6` porting caveat.** The flaw survives rollback — baseline `PerpLogic.sol:982` is
`int24 tick = zeroForOne ? startingTick - 1 : startingTick;` inside `crossTicks` (`:979-1000`),
called post-swap from `:687`. But the two halves do not port identically. The
`tick = startingTick` half maps 1:1 and fixes the stale funding accumulators at `:992-994`.
The `<` → `<=` break-condition half was derived against the LP-fee segment loop introduced by
`6e07e2f`; at baseline the break tests `tick` *after* assignment (`:988`), so flipping it
changes which boundary is funding-crossed. Port that half only with its own regression test.

**Nothing in the entire range touches rd3-C-01, rd3-C-02 or rd2-C-02.** The only Critical
addressed by merged work is rd2-C-01.

---

## Tests: the highest-value artifact in the range

~883 added lines across 17 files. Most encode invariants that are **true at baseline** and
survive the restructure. Port these even where the corresponding fix is superseded.

**Port as-is:**
- `OpenTaker.t.sol::test_openTaker_AfterIdle_StoresPreSwapEma` — the single most valuable
  regression in the range (rd1-H-03). States the checkpoint invariant *behaviorally*, so it
  survives the `checkpoint()` collapse.
- `perp-factory/PerpFactory.t.sol::test_createPerp_DirectPoolInitializeReverts...` — pairs
  with re-applying `6ba93db`; independent of every cluster.
- `libraries/AccountBadDebt.t.sol` — 4 of 5 tests are pure behavioral specs. Invert the 5th
  (`RevertsOnUint128Overflow`) to "does not wrap" once the accumulator widening lands.
- `LiquidateMaker.t.sol::test_liquidateMaker_PreservesResidualUsdWithoutBadDebt` — states the
  rd1-H-07 invariant **without** prescribing the revert that spawned rd2-H-06. Exactly the
  right shape.
- `LiquidateTaker.t.sol` fee-eligibility and pre-action-mark tests — port as red tests, turn
  green with `settlementQuote()`.

**Port the invariant, retarget the assertion:**
- `TickCrossingBoundary.t.sol` (160 lines, new) — best-constructed test in the range; encodes
  rd2-C-01. The setup harness transfers verbatim, but its fee assertion has no target at
  baseline (it depends on `6e07e2f`). At baseline the defect shows as stale
  `s.ticks[T].cumlFundingOppX96` — assert the funding-outside flip instead.
- `LpFeeGrowth.t.sol` — this *is* rd1-H-04 as an executable spec, and it is baseline-true.
  Port as a spec; drop its coupling to `lastLpFeeGrowthInsideX128`.
- `Admin.t.sol` — port the invariant but write it so it does **not** require reading the
  outgoing beacon; that requirement is what spawned rd3-M-12. Its four mocks (`FixedFunding`,
  `IndexAndEmaFunding`, `FixedFees`, `FixedBeacon`) are reusable infrastructure worth porting
  regardless.
- `AdjustMaker.t.sol` / `AdjustTaker.t.sol` — port, but **add the case they miss**: per
  rd3-C-01 a notional increase at `marginDelta >= 0` must also be gated at initial margin. As
  written, these two tests would certify the exact `marginDelta`-sign gate that produced the
  Critical.

**Hold with their parent commit:** `EventData.t.sol` (100% coupled to the new event ABI);
`PerpLogicHarness.sol` + `PerpLogicMath.fuzz.t.sol` (two halves of `88ac7f1`).
