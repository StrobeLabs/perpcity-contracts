# Trust Assumptions and Intended Behaviours

PerpCity is a set of independent markets. `createPerp` takes an `owner` and a `governor` chosen by the
creator; the governor is expected to be a delayed authority (an OZ `TimelockController` for PerpCity
markets). Each market is configured by the trusted modules it installs. This document records what PerpCity
assumes about those actors and about off-chain operations, and which contract behaviours are deliberate
design choices. Security research should treat a report as out of scope when it depends on breaking one of
the assumptions below or "fixes" one of the intended behaviours.

## 1. Actors and trust

| Actor                              | Trusted for                                                                                                                                         |
| ---------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------- |
| Market owner                       | `collectCreatorFees`, `lowerTvlCap`, `setEmaWindow`, `setLatency`, donation toggle; controller guardian (restrict-only)                             |
| Market governor                    | module and beacon rotation, `setWithdrawalController`, `setTvlCap`, `setGovernor`, `abdicate`; every loosening controller action                    |
| Module owners                      | in-module parameters: `Fees`, `Funding`, `Pricing`, `PriceImpact` setters are `onlyOwner` and immediate; `MarginRatios` changes wait `UPDATE_DELAY` |
| Beacon                             | the index and its `updatedAt`                                                                                                                       |
| Keeper                             | periodic `touch()` (section 3.1)                                                                                                                    |
| Liquidators and backstoppers       | timely intervention before fee-debit insolvency (section 3.4)                                                                                       |
| Uniswap V4 protocol-fee controller | Native protocol fees remain zero for every PerpCity pool                                                                                            |

- **Third-party markets are not PerpCity's responsibility.** `createPerp` is permissionless and
  `ModuleRegistry` is informational. PerpCity does not maintain, monitor, or configure markets created by
  third parties; their configuration and upkeep are out of scope.
- **Modules and the beacon are trusted.** They can move mark price, funding, fees, and liquidation
  eligibility. `Perp` enforces only: `validateSwapFeeRates` (creator + insurance + LP fee ≤ 1e6, protocol
  fee within the remainder), swap clamping to `MIN_SWAP_SQRT_PRICE`..`MAX_SWAP_SQRT_PRICE`, and
  `SafeBeaconIndex.read` (stale, future-dated, out-of-domain, or unreadable index reverts). The production
  modules add their own bounds (`priceImpactBound < WAD`, `maxPremiumRatio < WAD`, `init > liq > backstop`).
  Assume a hostile module can do anything those checks do not prevent.
- **Rotation targets are verified off-chain.** `setWithdrawalController` stores the address unchecked (the
  zero address disables routing); module setters only accrue and refresh rates; `setBeacon` checks only that
  the new beacon is readable. Rotating to a broken contract is an operator error.
- **Uniswap V4 native protocol fees must remain zero.** `PoolKey.fee = 0` disables only the native LP fee; the external Uniswap controller can later enable directional protocol fees, in which case the contract accounting can deviate from the pool liquidity. It is assumed that in such cases, enough time will be provided by the Uniswap team to us so that the liquidity can be migrated to a new contract that handles Uniswap fees.
- **The governor's delay must be at least `MarginRatios.UPDATE_DELAY`**, otherwise swapping the module
  outruns the in-module timelock. `Perp` cannot enforce this.

## 2. Parameter constraints

These relationships are **not enforced on-chain**. Re-validate them on every deployment and every governed
parameter change.

### 2.1 Liquidation ratio vs. price-impact band

Liquidation eligibility is deliberately decided on the manipulation-resistant mark, never on the AMM price.
`liquidateTaker` subtracts the nominal liquidation fee (`fees.liqFee()` × closed value) from mark-based
equity, then closes through `PerpAmmLogic.swap` inside the `sqrtPriceBounds` band (mark ± δ, relaxed only
toward the mark). Swap fees and slippage come out of margin; the paid liquidation fee is capped at
post-close equity, so it cannot itself mint bad debt, but any remaining shortfall goes to
`accountBadDebt`. A liquidated maker with residual exposure converts to a taker and closes through the same
path later, so this constraint applies to both sides' ratios; every maker liquidation step caps its fee at
the equity above the residual's taker liquidation buffer, so the reward cannot consume it. The liquidation
ratio must leave enough equity that, once liquidation starts, the permitted execution loss does not create
bad debt.

```text
Mark price           $100
Price-impact bound δ 10%
Liquidation ratio    5%
Position value       $100,000

Equity just above liquidation:   $5,100
Worst bounded close loss:      −$10,000
Result:                         −$4,900 bad debt
```

Required relationship, as a conservative upper bound (swap fees are charged on executed quote volume):

```text
liquidationRatio >= δ
                  + maxSwapFee × (1 + δ)
                  + liquidationFee
                  + safetyBuffer
```

Example: `5.0% slippage + 0.5% swap fees + 1.0% liquidation fee + 1.5% buffer` requires a liquidation ratio
of at least 8%. A market that wants a 5% liquidation ratio needs a band around 2%.

Re-run the check whenever δ increases, the liquidation ratio decreases, the swap-fee maximum increases, or
the liquidation fee increases. A wider band requires earlier liquidation; a lower ratio requires a narrower
band.

### 2.2 Backstop ratio

`backstopMaker` / `backstopTaker` require full equity below the backstop ratio before and at or above the
liquidation ratio after `marginIn`; no swap or liquidity removal is involved. The ordering
`init > liq > backstop` is enforced by the production `MarginRatios` module. What is not enforced is the
gap: backstop must become available while enough equity remains to make takeover economical.

```text
backstop equity buffer > worst expected close costs
                       + adverse-move buffer
                       + keeper risk premium
```

The backstop ratio does not need to cover closing costs the way the liquidation ratio does, because a
backstop adds collateral instead of closing through the AMM. After a backstop, however, the position should
be restored sufficiently above the liquidation threshold, ideally to initial margin or another explicit
recovery ratio. The on-chain gate enforces only the liquidation ratio and is a floor, not a safety
guarantee: a minimum-accepted backstop can be liquidatable in the next transaction.

### 2.3 Expected index range vs. the AMM price domain

The AMM's hard price domain is `1e-6`..`1e6` (`MIN_SQRT_PRICE_X96`..`MAX_SQRT_PRICE_X96`). PerpCity
assumes each market's expected index range, including its maximum EMA premium and price-impact
configuration, stays materially inside that domain. If the full mark-relative band crosses a hard boundary
while the pool rests there:

- movement toward the mark is physically impossible;
- movement away from the mark is rejected by the asymmetric price-impact rule;
- taker reductions and liquidations may be blocked; and
- backstopping can transfer or recapitalise the position but cannot unwind the blocked exposure.

Validate for every deployment and parameter update:

```text
expectedMaxIndex × (1 + maxPremiumRatio) × (1 − priceImpactBound) < maximum AMM price
expectedMinIndex × (1 − maxPremiumRatio) × (1 + priceImpactBound) > minimum AMM price
```

PerpCity will not deploy markets whose expected range approaches these boundaries without additional
market-specific index limits. Breaching this assumption is a configuration and operational risk; the
validation is not a protection against a hostile trusted module.

## 3. Operational requirements

### 3.1 Periodic `touch()`

`touch()` runs `accrue` then `refreshRatesAndEmas`, and reverts while the beacon observation is older than
`latency`. Accrual is lazy: an idle interval settles at the previously cached rates and mark, however many
beacon updates it spans. PerpCity must operate an independent keeper or cron job that:

- calls each active market at a configured maximum interval even with no trading activity;
- uses multiple independent executors where practical;
- monitors `rates.lastTouch` and alerts before the interval is breached;
- alerts separately when beacon reads or rate refreshes revert; and
- publishes the configured cadence as a market trust assumption.

Touching bounds the unobserved period; it cannot pin the timestamp at which an external beacon report
changed, and a report submitted just before `touch()` is still observed across the whole elapsed interval.
Oracle freshness, deviation checks, bounded mark pricing, and same-block protections remain required.

### 3.2 Checkpoint in-module parameter changes atomically

Swapping a module address goes through `Perp`, which accrues under the old module and refreshes under the
new one. The in-module setters on `Fees`, `Funding`, `Pricing`, and `PriceImpact` are immediate and never
call into `Perp`, so the cached `rates` keep the old parameter until the next accrual, and the elapsed
interval then settles at the old rate. Rate-affecting parameter updates must be batched into one
governance transaction or multisig batch:

```text
Perp.touch()            // settle the elapsed interval under the old parameter
module.setParameter()   // change the configuration
Perp.touch()            // refresh the cached rate under the new parameter, no elapsed time accrued
```

`MarginRatios` needs no sandwich: ratios are read live at every gate, which is why that module is timelocked
instead.

### 3.3 TVL cap is a blast-radius control

`_checkTvlCap` runs on every fresh USDC ingress: `totalMargin + insurance + creatorFees + protocolFees +
amount ≤ tvlCap`. Escrowed withdrawal claims count as already exited, and an exceeded cap never forces
exits. The on-chain cap is not the cap normal users face: the product flow enforces tighter per-user and
per-market admission limits off-chain, and the contract cap bounds accounted TVL if the UI is bypassed,
leaving headroom for direct deposits and rescue actions. Off-chain monitoring tracks usage to avoid
denial-of-service against the cap.

### 3.4 Timely intervention before fee-debit insolvency

Funding, utilization payments, LP fees, and trading PnL settle lazily. Profitable counterparties may withdraw
gains before the losing position closes and its deficit reaches `accountBadDebt` (section 4.3).

A taker liquidation executes its closing swap, credits the applicable fees to `feeFund`, then calls
`removeSwapFeesFromMargin` before `accountBadDebt`. If earlier settlements leave `totalMargin` below the
closing swap's `feeFundFeeAmt`, the checked subtraction reverts the entire transaction before insurance
can cover the deficit, even when the insurance balance would be sufficient.

PerpCity accepts this delayed-intervention risk. Supported markets require:

- independent liquidators continuously monitoring positions and submitting liquidation as soon as eligible;
- liquidation ratios covering maximum swap fees, permitted price impact, liquidation fees, and a safety
  buffer (section 2.1);
- a backstop threshold that leaves takeover economical after closing costs and keeper compensation
  (section 2.2);
- independent backstoppers adding collateral before counterparties' settlements leave too little
  `totalMargin` for the forced-close fee debit; and
- keeper availability and transaction inclusion allowing at least one liquidation or backstop before
  `totalMargin` becomes insufficient for the forced-close fee debit.

Withdrawal controls delay payouts to recipients, but queued funds leave `totalMargin` immediately. They
do not extend the window before closing-fee accounting can fail.

`backstopTaker` adds fresh margin without a closing swap or swap-fee debit. A successful backstop restores
the position to at least the liquidation ratio and transfers ownership; the recipient can then attempt a
normal close. Insurance alone does not guarantee liquidation liveness.

## 4. Intended behaviours

Each item below is a deliberate design choice. Reports that describe it as a bug are out of scope.

### 4.1 Liquidations can be blocked

- **Maker liquidations** revert with `LongCloseCapacityExceeded` / `ShortCloseCapacityExceeded` when
  removing the liquidity would leave taker open interest without physical close capacity. Physical close
  capacity counts each range's liquidity at any price, so it guarantees that open interest can be filled
  somewhere in the pool, not that a close fits inside the band.
- **Taker liquidations** revert with `PriceImpactTooHigh` when the forced close would leave the band.

PerpCity accepts this because a backstop resolves the position in place, with no swap and no liquidity
removal, so an unhealthy position never requires an unbounded forced swap. Normal liquidation is the
first-stage resolution; backstop is the second stage and must be reachable while enough equity remains to
incentivise it (section 2.2).

### 4.2 Backstop forfeits the owner's rights

Once full equity falls below the mark-based backstop ratio, the owner forfeits the position. Anyone may
call `backstopMaker` / `backstopTaker` with `marginIn` and a `positionRecipient`; ownership is reassigned
after the accounting succeeds. There is no cooldown: the recipient may close immediately and keep all
residual value, including value arising from mark/AMM divergence.

### 4.3 Bad debt and settlement ordering

- **Position health uses nominal equity.** Every gate calls `isHealthy(margin + pnl, value, ratio)` with no
  haircut. Bad debt is a market-level claim impairment, not a position-specific loss, and haircutting health
  would trigger liquidations without changing the market's aggregate deficit. The haircut is applied once,
  in `transferMargin`, when a payout leaves: `socializeLoss` withholds `badDebt / (totalMargin + badDebt)`
  of the amount and retires that much debt.
- **Settlement ordering is a known, bounded risk.** Liquidity is pooled and bad debt is recognised lazily,
  in `accountBadDebt`, when an insolvent position is closed or liquidated. A profitable position may settle
  before the corresponding loss is recorded, so earlier payouts take priority over later claims.
  `totalMargin` bounds payouts to accounted collateral but does not remove this ordering risk. Once
  recorded, the loss is socialised consistently across all subsequent payouts. Maker margin requirements,
  capacity and price-impact limits, permissionless liquidation and backstop, and the withdrawal rate limiter
  reduce the probability and bound the outflow.
- **UI restrictions during bad debt are policy, not a contract requirement.** PerpCity may block new or
  risk-increasing actions in the UI and display the current haircut. Direct callers who enter while bad debt
  exists knowingly accept the impaired payout claim.

### 4.4 Fee accounting under bad debt

- **Fees are socialised once, at accrual.** `accrueSwapFees` haircuts the creator and protocol portions of
  every swap fee against the bad debt outstanding at that moment and credits only the remainder to
  `feeFund`; `removeSwapFeesFromMargin` removes exactly that remainder from `totalMargin`, making it a
  finalised claim. `collectCreatorFees` / `collectProtocolFees` zero the bucket and pay it through
  `releasePayout` with no second haircut. Bad debt created later does not retroactively impair the claim,
  so its value does not depend on collection timing.
- **Fees are not first-loss insurance.** Creator, protocol, and LP swap fees are mandatory execution costs
  charged before a position's final equity is determined. `accountBadDebt` receives equity already net of
  those fees and records the full shortfall. Clawing back finalised fees on an insolvent forced close would
  make fee recipients act as first-loss insurance; that role belongs to the insurance reserve, with any
  uncovered remainder socialised as bad debt.
- **Insurance repays bad debt after fee socialisation.** Within the same `accrueSwapFees` call, the
  insurance portion goes through `creditInsurance`, which repays outstanding debt dollar-for-dollar before
  rebuilding the reserve. This ordering is conservative for market solvency and preserves fee conservation.
  Insurance-first ordering would be an alternative economic allocation, not a security fix.

### 4.5 Positive PnL and risk

The initial-margin branch of `_checkActionHealth` uses `admissionEquity = settledMargin + min(pnl, 0)`, so
unrealised profit can never fund new exposure, nor a withdrawal that does not reduce exposure. The repair
branch uses full signed equity, so
positive PnL may continue backing residual risk during a proportional reduction, including dust short
backing after a maker-to-taker conversion.

### 4.6 Beacon semantics

- **`updatedAt` is the on-chain processing time.** `StandaloneBeacon` and `MemberBeacon` stamp
  `block.timestamp` when an update is processed, not when the price was signed; `CompositeBeacon` reports
  the oldest constituent. This is a conscious choice, and `latency` is measured against it.
- **A malicious outgoing beacon can grief `setBeacon`.** The new beacon is validated with
  `SafeBeaconIndex.read`. The outgoing beacon is read through a `staticcall` to `readBeaconIndex`; any
  failure, including short or malformed return data, falls back to the incoming index and emits
  `BeaconRecoveryUsed`. The outgoing beacon still receives almost all forwarded gas and can burn it, leaving
  only the EIP-150 reserve for accrual and migration. Because that requires a malicious beacon installed by
  the market's own governor, it is out of scope.

### 4.7 Withdrawal bucket can be exhausted by recycling collateral

`requestPayout` debits `rateLimit.available` on every instant payout, and the bucket refills linearly at
`refillPerSecond` up to `capacity`. Deposits go through `transferMargin` and never touch the controller, so
a healthy position owner can repeatedly deposit, withdraw the same margin, and reuse the returned USDC to
drain availability. This cannot take other users' funds; it can cheaply force unrelated withdrawals into
the delayed claim path and continuously consume refill capacity. Accepted as a liveness cost of the rate
limiter.

### 4.8 Accumulated V4 rounding dust can block the last maker's exit

Every V4 liquidity change can round token0 against the maker: additions round the amount paid up and removals
round the amount returned down. Repeated partial removals, additions, or liquidations can therefore accumulate
a residual perp balance even when the maker did not deliberately take that exposure. The residue is bounded per
liquidity change, but not by one fixed atom across the lifetime of a position.

The same dust affects every full exit, not only the last maker's. An `adjustMaker` call that removes all
liquidity usually converts the position into a taker holding a few wei of perps and the remaining margin.
Conversion requires at least `MIN_OPENING_MARGIN`, so the call cannot also withdraw the whole margin; a
separate `adjustTaker` that closes the dust releases the rest. Integrators should bundle the two calls or
close converted dust positions automatically.

After all maker liquidity is removed, a nonzero residual converts to a taker and remains subject to the normal
physical close-capacity check. Because the exiting maker's close capacity is removed first, the last maker on
that side may revert with `LongCloseCapacityExceeded` / `ShortCloseCapacityExceeded`; the same can happen during a
full maker liquidation. PerpCity accepts this liveness edge case rather than adding a separate rounding ledger or forgiving
a fixed amount that cannot cover an arbitrary number of liquidity changes.

Operations may supply replacement maker liquidity, including from a PerpCity-controlled position, to provide
sufficient physical closing depth. This does not guarantee an exit: voluntary
conversion must still meet taker admission requirements, and the subsequent close must pass normal execution
checks. In the rounding-only case described here, the residual exposure consists of accumulated rounding dust.

### 4.9 Residual exposure stays on the maker accounting path while liquidity remains

A maker may retain directional perp exposure large relative to its remaining liquidity. There is no
minimum remaining liquidity or maximum residual-exposure ratio. While `maker.liquidity != 0`, that
exposure is excluded from taker open interest and pays no taker utilization fees. Maker funding,
valuation, margin-health, and capacity rules still apply.

Removing the final liquidity unit converts any nonzero residual exposure into a taker position. It then
enters taker open interest and utilization accounting, subject to physical close-capacity checks;
voluntary conversion must also satisfy taker admission requirements. Conversion can revert if the
remaining market cannot support the exposure.

Retaining negligible liquidity to remain a maker, avoiding taker utilization fees on that residual, and
conversion rejected by these capacity checks are accepted consequences of this classification. Broken
accounting conservation, unauthorized value extraction, or bad debt outside an explicitly accepted
capacity or liquidation-liveness constraint remain in scope.

### 4.10 A side with no in-band depth pays the maximum utilization fee

Utilization capacity is recomputed at every rate refresh from pool liquidity inside the price-impact band,
split at the index clamped into the band: long capacity is the perp depth between the band's lower edge and
the index, short capacity the depth between the index and the band's upper edge. Because the split is at the
index rather than the pool price, a trade cannot move depth from one side's capacity to the other, so no trader
can set the other side's rate. Only that liquidity earns utilization fees. Fees on open interest above it accrue to the
utilization reserve, which is credited to insurance, after repaying bad debt, when the taker's position
settles.

When a side has no in-band depth, its utilization is 100%, and takers on that side pay the fee curve's
maximum rate, all of it to the reserve. This is deliberate: the maximum rate is the signal that brings
closing liquidity back, and the first maker to add in-band depth on that side receives the fees from then on.

Accepted consequences:

- Takers on a side without in-band depth pay the maximum rate even when they cannot reduce, because every
  close would leave the band (section 4.1). `Fees` caps the curve at 100% of notional per day; the deployment
  script's curve reaches 10% per day, enough to consume a 10x position's margin in about a day.
- In-band depth can disappear because makers withdraw or because the index moves away from their ranges.
  Physical close capacity counts liquidity at any price (section 4.1), so out-of-band liquidity lets in-band
  makers withdraw while takers are open. Below the price this is cheap: a range near `MIN_TICK` holding
  5 USDC adds millions of perps of long close capacity.
- An index move can also carry the band away from the pool price. The band is centred on the mark, which
  follows the index at once, while the pool price moves only with trades. When the pool price is outside the
  band, both sides have zero capacity, and every taker, long and short, pays the maximum rate until a trade
  brings the price back inside. A narrower price-impact band (section 2.1) makes this more frequent: with a
  2% band, a 2.5% index move is enough.
- The reserve receives the fees; no maker or keeper profits from the gap.

Operations should alert when a side's in-band capacity reaches zero while that side has open interest, or
when the pool price leaves the band, and may supply in-band liquidity or trade the price back, including from
a PerpCity-controlled position (section 4.8).

### 4.11 Utilization upkeep gas grows with the ticks in the band

Every action recomputes capacity by walking the initialized ticks from the pool price through the index to
each edge of the band. The walk runs only while the pool price is inside the band, so it never leaves the band,
however far the pool and the band separate during a dislocation. The first action in a block after time has passed also distributes utilization rewards along the
same walk, writing each crossed tick twice. Gas therefore grows with the number of initialized ticks in the
band, and anyone can add ticks with minimum-margin ranges, recovering that margin when they close.

The band's width bounds the cost. With 64 narrow ranges in a 10% band, the first action in a block uses
about 2.2M gas and later actions in the same block about 0.6M, against about 0.2M and 0.1M with none: a few
cents per action on Arbitrum at its usual gas price, and well below the block gas limit, so liquidations
stay executable. A narrower band admits fewer ticks and costs proportionally less.
