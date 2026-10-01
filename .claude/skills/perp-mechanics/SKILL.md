---
name: perp-mechanics
description: Deep reference for PerpCity market accounting — storage layout, lazy accrual, funding and utilization, maker capacity, swap fees and bad-debt socialization, live timelocked margin ratios, the exposure-aware adjustment gate, liquidation and backstop gates, mark pricing, and the withdrawal controller. TRIGGER when editing or reviewing src/libraries/Perp*Logic.sol, src/modules/**, src/WithdrawalController.sol, Structs.sol, or when reasoning about solvency, position health, or invariant failures in perpcity-contracts.
---

# PerpCity market mechanics

Read `AGENTS.md` first for layout, roles, and commands. This file is the economic model only.

`src/libraries/PerpLogic.sol` carries an authoritative doc header — treat it as the source of truth and update
it alongside any change here.

## Storage

`PerpStorage` lives once in `Perp`; libraries mutate it through a storage pointer. `s.modules` holds the trusted
module set; the pool id is passed in as a bare argument (immutables are unreadable under delegatecall).
Per-position state is split across three mappings keyed by the same `posId`:

- `positions[id]` — `Position`: signed `delta` (perp/USD inventory or debt), `margin`, and
  `lastCumlFundingX96`. `delta` is the raw V4 balance used for execution, PnL, capacity, and funding; margin
  ratios are never stored on positions.
- `makers[id]` — `Maker`: tick range, `liquidity`, combined LP/utilization fee-growth checkpoint,
  `MakerFunding` checkpoints, and the global `lastFundingCorrectionX128` checkpoint.
- `takers[id]` — `Taker`: total-utilization and reserve-utilization payment checkpoints per side.

**Position type is derived, not stored:** `makers[id].liquidity != 0` means maker, otherwise taker. `Perp` guards
entry points with `NonMakerPosition` / `NonTakerPosition` on exactly that test. Existence is `positionOwner[id]
!= address(0)` and nothing else — valid positions can transiently hold zero-valued economic fields, and
conversion changes which detail struct is populated.

Aggregates: `oi` (long/short taker OI), `cap` (strict-band closing capacity), `utilizationBand` (cached bounds),
`emas` + `cumls` + `rates` (price and rate accounting), `feeFund` (`insurance`/`creatorFees`/`protocolFees`, all
`uint80`), `solvencyState` (`badDebt` + `totalMargin`, one slot), `ticks[tick]` (per-tick funding and LP-fee outside-growth), and
`fundingState` (exact active sums of funded base, fractional maker inventory, and maker liquidity).

`totalMargin` is withdrawable active collateral: settled margin, unclaimed position profits, and insurance
already consumed to cover realized losses. `accountedTvl()` = `totalMargin` + all three fee buckets.

## Accrual

Every position-changing action starts with `PerpLogic.accrue`, which advances `cumls` using the *previous*
`rates` over elapsed time and returns a `Snapshot` (tick, sqrt AMM price, spots, EMAs, mark). The no-argument
`accrue` / `previewAccrue` overloads read the index through `SafeBeaconIndex.read`: a stale, future-dated,
out-of-domain, or unreadable observation reverts and never enters EMA or risk state. After anything that moves spots, OI, or
capacity, `refreshRatesAndEmas` re-reads the modules for new rates.

Accrual is **lazy and does not subdivide across beacon updates**. If the index moves while the market is idle,
the next `touch()` or action accrues the whole idle interval at the stale rate and mark. Keepers reduce this
path-dependence by touching on beacon updates. Any change to accrual ordering must preserve this contract or the
invariant suite's ghost accounting breaks.

`emaWindow` (EMA decay timescale) and `latency` (max beacon-observation age) live in `PerpStorage` — libraries
read them through the `s` pointer — and are **owner-mutable**. `setEmaWindow` follows the module-setter pattern — accrue under the old window, set, refresh
— so the new window only shapes decay going forward. `setLatency` deliberately does not accrue: accrual reads
the beacon, and raising latency must stay callable while the current observation is stale (it is the recovery
path for a market frozen on a slow beacon).

`PerpPreviewLogic.previewAccrue` mirrors this in memory for `previewPosition`, so preview and write-path
settlement share the same math by construction. Keep them in lockstep.

## Funding and utilization

- Funding is per-day per unit of USD exposure, `1e18`-scaled, from the `IFunding` module. Positive means longs
  pay shorts. Settled against margin on adjust / liquidate / backstop / close / convert: positive funding is
  subtracted, negative credits.
- Positions fund on their raw `delta.amount0`; `fundingState.baseX96` is its aggregate (× 2^96). Maker inventory
  uses one quantized `Q192 / sqrtPriceX96` basis, exactly additive across liquidity fragments and updated through
  swaps. V4 rounds every liquidity change against the maker, so raw balances carry pool-dust residue the exact
  inventory does not; it pays and receives funding like any balance, and the correction socializes its
  counterpart across makers.
- Taker/base funding checkpoints off `cumls.fundingX96`. Maker inventory funding is range-dependent and
  reconstructed from `TickInfo` outside-growth at the range bounds (`makerCumlFunding` →
  `MakerFunding{below, within, divSqrtPriceWithin}`), which is why
  `PerpTickLogic.crossTicksAndAccrueSwapFees` must replay every tick crossing a swap performs.
- Any aggregate base-plus-inventory discrepancy is assessed through `fundingCorrectionX128`, distributed over
  active maker liquidity. Both divisions round toward positive assessments, so settlement order and maker
  fragmentation cannot turn principal rounding into an unbacked funding claim.
- Takers accrue total utilization payments and a reserve-directed subset. Eligible closing liquidity earns
  the share backed by `min(OI, cap)`. Fee-only virtual tick traversal allocates this share through LP-fee
  growth without changing pool, physical-capacity, or funding state. Long rewards go below the price, short
  rewards above it. `pendingLpFees` includes both maker fee sources; maker `pendingUtil` is zero.
- `Perp` supplies utilization to `IFees.utilFees` as an **E6 bucket floored** from `openInterest / capacity`.
  The bucket is capped at E6, including zero capacity. Positive utilization under one ppm arrives as zero.
  Modules must evaluate the bucket as given and must not assume hidden precision.

## Capacity and open interest

Only the **physical** ledger gates OI. Economic capacity is recomputed from current pool liquidity inside
cached strict module bounds, clamped to global bounds. Outside the band, both economic sides are zero.
Accrual allocates the elapsed interval using its old band before a pool or configuration change; refresh
then caches the new band, capacity and rates. Deposit history carries no fee weight. Convergence-relaxed
swap bounds never expand fee eligibility.

The **physical** ledger (`s.physicalCap`, uint256 X64 per closing direction) tracks what the pool can
actually execute: maker liquidity changes credit or debit their `calcCapacityX64` contribution classified
at the *current* AMM price — removals never debit the stored add-time value — mapped crosswise
(below-price room backs long closes, above-price inventory backs short closes), and every swap rotates
its filled amount0 between the two directions (`PerpAmmLogic.rotatePhysicalCapacity`).
`_checkPhysicalCapacity` (`Long/ShortCloseCapacityExceeded`) runs on both sides after every pool mutation
and OI change — taker swaps, maker changes, conversions, maker liquidations — so wrong-direction liquidity
cannot replace depth backing existing OI, and a maker liquidation that would strand taker OI reverts
(backstopping remains the in-place route). Physical removal debits clamp at the ledger floor: the pool's
self-favoring sqrt-price rounding lets live re-evaluations exceed the rotation-tracked ledger by sub-atom
dust, and a strict subtraction would let that dust block final removals.

Reserve allocation rounds up per perp; maker allocations and realized reserve round down. Each virtual
segment floors its quote allocation and fee growth, leaving bounded dust in active collateral.

## Fees and solvency

The backing V4 pool is created with a **zero LP fee**: nothing is charged or donated through Uniswap. Taker
swaps pay fees in USDC out of margin on absolute USD volume, split into LP / creator / insurance / protocol.
LP fees are credited to in-range makers through the market's own `cumls.lpFeeGrowthGlobalX128`. The tick replay
quotes all module swap-fee rates at each segment's active liquidity, using one fixed pre-swap spot/EMA snapshot;
identical-liquidity segments reuse a quote. V4's token1 rounding — up for a buy's input, down for a sell's output
— makes the segment volumes sum to the swap's `|amount1|`. LP fees round up and accrue to makers per segment;
creator and insurance rate products sum across segments and round up once each per swap. The protocol fee applies
to total volume at the value cached in `PerpStorage`, refreshed only by `syncProtocolFee()`.

`_validateSwapFeeRates` enforces `protocol + creator + insurance + lp <= 1e6`. `Constants.MAX_PROTOCOL_FEE` is a
system-wide `0.01e6` (1%) constant, so fee modules must keep their own three fees within the remaining 99%.

Bad-debt path: a closed or liquidated position with negative equity draws on insurance first
(`creditInsurance` / `accountBadDebt`); the remainder becomes `solvencyState.badDebt`. While bad debt exists,
outgoing margin and fee payouts are haircut by `socializeLoss`, and new insurance inflows repay bad debt before
rebuilding the insurance balance. `openTaker` and a positive `adjustTaker` `marginDelta` credit the incoming
deposit to `totalMargin` before that transaction's creator/protocol swap fees are socialized, so the claim
base includes the incoming collateral. A negative `adjustTaker` `marginDelta` transfers after fee
removal so a withdrawal cannot shrink the same claim base. `donate()` repays bad debt first, then credits
insurance. Utilization reserve remains a receivable until taker adjust/close/liquidate/backstop, then
repays bad debt first and credits insurance with the remainder. Only that finalized remainder leaves
`totalMargin`. Rescue deposits and terminal loss coverage precede the debit; outgoing payouts follow it.
`pendingReserveUtil` is part of `pendingUtil`, never an additional charge.

## Margin ratios, liquidation, backstop

`IMarginRatios` returns `(init, liq, backstop)` per side, requiring `init > liq > backstop`. **They are read
live** at the start of every gate — opens, adjustments, conversions, liquidation and backstop eligibility,
previews — and the same tuple is used throughout that action; nothing is stored on the `Position`, so ratio
changes apply to all outstanding positions. Because a raised `liq`/`backstop` instantly changes eligibility, the
production module timelocks every tuple change (`scheduleMaker/TakerMarginRatios` → `UPDATE_DELAY` →
`executeMaker/TakerMarginRatios`, cancellable by the owner, executable by anyone; one pending update per side).
The market governor's own delay must be ≥ the module's `UPDATE_DELAY`, or swapping the module outruns the
in-module timelock — `Perp` cannot enforce this on-chain.

Voluntary opens and adjustments pass **one exposure-aware gate** (`_checkActionHealth`; opens with
`repairEligible = false`), with pre- and post-action health measured at the same frozen `snap.markPrice` after
settling funding, utilization, LP fees, and swap fees. The action passes if post-health ≥ live `init`, or — the
repair exception — if it creates no new exposure, does not withdraw margin, and leaves
health no worse (`_healthNotWorse`: signed equity, exact 512-bit cross-multiplied comparison). New exposure =
opening from flat, flipping taker side, growing `|perp|`, or adding maker liquidity. The `init` branch uses
**cash-backed admission equity** (`admissionEquity` = settled margin + `min(postPnl, 0)`): unrealized profit,
including mark-versus-execution basis, is never initial-margin collateral, no matter which action or how many calls
ago created it. This is path independent, so a dislocated AMM cannot mint opening collateral and splitting an open
across calls cannot launder the first call's basis into the next; losses always count. Voluntary maker-to-taker
conversion applies the same admission equity against taker `init`, and `previewPosition.meetsInitialMargin`
reports it. Trade-off: unrealized profit cannot fund more leverage or a withdrawal until it is realized by closing.
Full closes settle normally, outside the gate.

Maker position value (the health denominator, `PerpLogic.valPnl`) is the larger of the range's live inventory and
the position's perp debt (`|amount0|` when `amount0 < 0`), both at mark; a long residual (`amount0 > 0`) is held
outside the range and adds to the inventory. The perps a range has sold are already represented by the USD in that
inventory, so they are never added on top: doing so counted every sale twice and let a same-block walk (frozen
mark) push a healthy maker through its liquidation and backstop thresholds. The debt is the short left once the
range sells every perp it holds, so it already counts the inventory still to be sold. Counting only the uncovered
short (`|amount0| - perps`) read the pool price at first order and understated ranges with crossing history
(liquidity taken off above the range, price back below): a push could seize a healthy maker, and such ranges could
free margin or add liquidity without margin. At a fixed mark a pool move raises the value by at most what it raises
PnL, and a short maker's add raises the value by at least the perps it deposits, at mark (both fuzzed in
`PerpLogicMath.fuzz.t.sol`). PnL is lowest with the pool at the mark, so no trade can push a maker's health below its
at-mark level while that level is at most 100%.

Gates that differ in subtle, deliberate ways:

- Liquidation eligibility subtracts the prospective (nominal) liquidation fee from equity, then compares against
  `liqMarginRatio`. The paid fee is `min(nominal, max(post-action equity, 0))` and cannot itself consume insurance
  or mint bad debt. Every maker liquidation step, partial or full, first reserves the residual's taker liquidation
  buffer (`takerLiq × value at mark` of the residual a full removal would leave, which partial removals at one price
  keep), so the reward never takes what that residual's close needs; inside the buffer the fee is zero. The forced
  close *additionally* charges swap fees on closed volume and realizes slippage, all from margin. Taker `liq` must
  therefore sit comfortably above total swap-fee rate + a slippage allowance, or boundary liquidations mint bad debt.
- The backstop restoration gate checks **full** equity against `liqMarginRatio` without subtracting the fee. It
  is a floor, not a safety guarantee — a minimum-accepted backstop can be liquidatable in the next transaction.
- Partial liquidation additionally requires `healthImproved`.
- The maker liquidation fee base is value removed, less PnL lost to V4 principal-withdrawal rounding, with the
  removed inventory taken at the mark clamped into the range (not the live pool) so a push cannot inflate the fee.
  Residual exposure is valued as a taker and charged only if later liquidated. `previewPosition.nominalLiqFee`
  mirrors the full-size mark-based base; the old value-proration formula double-charged residuals.

Both `liquidateMaker(posId, feeRecipient, liquidityAmount)` and `liquidateTaker(posId, feeRecipient, perpAmount)`
take a partial amount. A full liquidation that pays residual equity out may revert if the owner cannot receive
USDC; such positions stay backstoppable once below the backstop threshold.

Maker close with residual perp exposure **converts** the position to a taker (`MakerConverted`) rather than
closing it; a voluntary conversion must meet the live taker `init` ratio, a forced (liquidation) conversion is
not gated, only fee-capped above the residual's taker liquidation buffer. If the conversion's net margin is
negative, the shortfall folds into the quote leg and margin is set to zero — no bad debt is booked there, because
cash-only equity ignores the perp leg. Position ownership survives conversion.

## Mark price

The index observation that feeds the mark is the `uint128` returned by `SafeBeaconIndex.read`. A failing outgoing
beacon is replaced via `setBeacon` recovery, which accrues cached rates once using a captured or incoming index
and does not re-read the broken beacon.

`IPricing.fairPrice` produces the mark used for PnL, position value, and liquidation eligibility. The production
`Pricing` module **anchors the mark to the index** and adds the EMA AMM premium, clamped to
`±index * maxPremiumRatio`:

```
fairPrice = index + clamp(emaAmmPrice - emaIndex, -index*maxPremiumRatio, +index*maxPremiumRatio)
```

The live AMM price is deliberately **not** an input. It remains the execution price for swaps, slippage, price
impact, LP accounting, and capacity, but weighting it into the mark would let a single swap move PnL, margin
health, and liquidation eligibility inside one transaction. Do not reintroduce `ammPrice` into the mark.

### Price-impact band

`IPriceImpact.sqrtPriceBounds` bounds post-swap AMM movement; swaps outside the accepted range revert
`PriceImpactTooHigh`. The production module returns a band symmetric around the **mark**, not the AMM or its EMA:

```
lower = mark * (1 - priceImpactBound)      upper = mark * (1 + priceImpactBound)
```

Anchoring to anything that follows the AMM is a ratchet — push the price to the edge, wait for the anchor to
follow, repeat. Anchoring to the mark caps total divergence, because the mark is itself bounded relative to the
index: the AMM can sit at most `(1 + m) * (1 + δ)` above the index and `(1 - m) * (1 - δ)` below it, where `m` is
`Pricing.maxPremiumRatio` and `δ` is `PriceImpact.priceImpactBound`. The two modules are therefore tightly coupled;
choose `m` and `δ` together against margin ratios, maximum position size, and directional liquidity. Both are
required to be strictly below `WAD`.

`PerpAmmLogic.swap` then relaxes whichever side of the band excludes the **pre-swap** price, using the exact
`snap.sqrtAmmPrice`:

```
accepted = [min(sqrtMin, sqrtPreSwap), max(sqrtMax, sqrtPreSwap)]
```

Inside the band that is a no-op. Outside it — after a mark move, a tightened `δ`, or a market created away from the
index — it keeps the corrective direction open: the AMM may travel toward the mark, as far as the opposite bound
(so a corrective swap may overshoot past the mark), but never farther away. Two consequences: a module cannot block
a corrective swap or halt the market, and an index jump large enough to relocate the band past the AMM lets a single
trade carry the AMM the whole way, which can make a wave of positions liquidatable at once.

## Withdrawal controller and TVL cap

One `WithdrawalController` clone per market, permanently bound at `initialize`. `PerpLogic.releasePayout` sends
accounted USDC payouts through it; a zero controller address means payouts wire directly. Governor-only
`claimSurplus` transfers unaccounted USDC directly, preserves the books, and reverts without surplus.

- **Instant path:** amount fits the `ExitRateLimit` token bucket (`capacity`, `refillPerSecond`, saturating) and
  releases aren't paused → USDC wires straight to the recipient.
- **Queued path:** otherwise the full amount escrows as a `Claim` behind the market's `challengeWindow`.
  Readiness derives from the **current** window, so guardian increases apply retroactively to pending claims.
  Position state always completes in the `Perp`; only USDC release is limited, so actions never revert for
  bucket-capacity reasons.

Guardian (= market `owner`) may only **restrict**, immediately: `pauseReleases`, `pauseClaim`, `reduceClaim`
(paused claims only; the removed amount goes to the market owner for manual redistribution, never socialized),
`lowerRateLimit`, `increaseChallengeWindow`. Every loosening action is `onlyGovernor`. Both roles resolve live
from the bound `Perp`. Rotating the controller leaves pending claims releasable under the old one — there is no
claim migration.

The security bound is `capacity + refillPerSecond * guardianResponseTime`. Detection is intentionally off-chain
(index `InstantPayout` / `ClaimCreated`, alert, then `pauseReleases`) — do not add on-chain anomaly heuristics.

`tvlCap` bounds `accountedTvl()`; fresh USDC ingress above it reverts `TvlCapExceeded`. Escrowed claims count as
already exited. Owner may only lower (`lowerTvlCap`), governor may set freely (`setTvlCap`). A cap already
exceeded blocks ingress only — it never forces exits.

## Invariants

`test/invariant/properties/PerpProperties.sol` (via `EchidnaTester.sol`) asserts, among others: solvency,
`accountedTvl <= tvlCap`, economic capacity matching a live strict-band reference, physical close capacity
`>= oi` on both sides, the physical ledger reconciling against two independent re-derivations at the current
AMM price — one over the Perp's active maker
records, one walking the pool's own tick bitmap and `liquidityNet` (tolerance scaled by the store's swap count,
since each swap can leave bounded pool-rounding dust) — plus the rounding *direction*: V4 rounds the post-swap
sqrt price in the pool's favour on both buys and sells, so the ledger may only under-report long-close and
over-report short-close depth. That over-report is real: at exact `oi.short == shortClose` the last short
close's all-or-nothing fill can come up atoms short (`test/fuzz/perp/PhysicalCapacity.fuzz.t.sol` pins the
counterexample and the recovery: a dust-capped above-price liquidity add restores the fill). Also margin-ratio
ordering, active positions have owners / closed positions do not, active positions have positive margin, bucket
`available <= capacity`, claim book matches `totalReserved`, controller balance covers `totalReserved`,
tick-range validity, conservation of insolvent losses (realized deficits equal consumed insurance + outstanding bad
debt + repayments, where deficits/consumed insurance come from `BadDebtAccounted` logs, haircut repayments from
`LossSocialized`, and the silent `creditInsurance` share is derived through the insurance bucket;
`HandlerBase._call` books them via `recordLogs`/`getRecordedLogs`), and the price-impact band around every accepted
taker swap (inside stays inside; outside only converges, never past the far bound — `HandlerBase._armBandCheck`
captures the band via `previewPosition` before the call and `_settleBandCheck` scores it into `Store`). It also pins
USDC custody (ingress = Perp + controller balances + payouts booked from the controller's
`InstantPayout`/`ClaimReleased`/`ClaimReduced` events), OI as an exact sum over active takers,
utilization charges covering maker allocations plus realized and pending reserve (bounded rounding dust),
the health denominator bracketed by each position's own balance sheet at the mark (net perp exposure and perp
debt ≤ value ≤ max(assets, liabilities), sold perps counted once), insurance/bad-debt exclusivity, the swap-band
price bounds, the claim lifecycle, nonnegative aggregate settled-plus-pending funding, `fundingState` matching sums
over active positions, active equity not exceeding `totalMargin + badDebt`, and — against a pre-call snapshot
`HandlerBase._call` takes — that `nextPosId`, the LP-fee/utilization cumulatives, and `rates.lastTouch` never
decrease. Handlers include partial maker removals (`reduceLiquidity`). Adding a handler changes the
reachable state space — re-check the CI invariant budget in `justfile` (`invariant-ci`: `--test-limit 64000`,
`--timeout 480`) if you do.
