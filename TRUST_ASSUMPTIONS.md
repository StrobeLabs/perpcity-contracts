# Trust Assumptions and Intended Behaviours

PerpCity is a set of independent markets. `createPerp` takes an `owner` and a `governor` chosen by the creator; the
governor is expected to be a delayed authority (an OZ `TimelockController` for PerpCity markets). Each market is
configured by the trusted modules it installs. This document records what PerpCity assumes about those actors and about
off-chain operations, and which contract behaviours are deliberate design choices. Security research should treat a
report as out of scope when it depends on breaking one of the assumptions below or "fixes" one of the intended
behaviours.

## 1. Actors and trust

| Actor                              | Trusted for                                                                                                                                                       |
| ---------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Market owner                       | `collectCreatorFees`, `lowerTvlCap`, `setEmaWindow`, `setLatency`, donation toggle, `upgradeToAndCall`; controller guardian, trusted with escrowed payouts (4.12) |
| Market governor                    | module and beacon rotation, `setWithdrawalController`, `setTvlCap`, `setGovernor`, `abdicate`; every loosening controller action                                  |
| Module owners                      | in-module parameters: `Fees`, `Funding`, `Pricing`, `PriceImpact` setters are `onlyOwner` and immediate; `MarginRatios` changes wait `UPDATE_DELAY`               |
| Beacon                             | the index and its `updatedAt`                                                                                                                                     |
| Protocol owner                     | `setProtocolFee`, `collectProtocolFees`, `setPerpImplementation` (the implementation new markets start from)                                                      |
| Keeper                             | periodic `touch()` (section 3.1)                                                                                                                                  |
| Liquidators and backstoppers       | timely intervention before fee-debit insolvency (section 3.4), internal liquidation regardless of profitability (section 3.7)                                     |
| Arbitrageurs                       | trading the pool back toward the mark (section 2.5)                                                                                                               |
| Uniswap V4 protocol-fee controller | Native protocol fees remain zero for every PerpCity pool                                                                                                          |

- **Third-party markets are not PerpCity's responsibility.** `createPerp` is permissionless and `ModuleRegistry` is
  informational. PerpCity does not maintain, monitor, or configure markets created by third parties; their configuration
  and upkeep are out of scope.
- **Modules and the beacon are trusted.** They can move mark price, funding, fees, and liquidation eligibility. `Perp`
  enforces only: `_validateSwapFeeRates` (creator + insurance + LP fee ≤ 1e6, protocol fee within the remainder), swap
  clamping to `MIN_SWAP_SQRT_PRICE`..`MAX_SWAP_SQRT_PRICE`, and `SafeBeaconIndex.read` (stale, future-dated,
  out-of-domain, or unreadable index reverts). The production modules add their own bounds (`priceImpactBound < WAD`,
  `maxPremiumRatio < WAD`, `init > liq > backstop`). Assume a hostile module can do anything those checks do not
  prevent.
- **Markets are upgradeable by their owner.** Each market is an ERC-1967 proxy of a shared `Perp` implementation.
  `upgradeToAndCall` is owner-only and immediate, so new code can change every behaviour here, including withdrawal
  routing; the owner key is a full-custody key (3.5, 4.12). The governor can `abdicate(upgradeToAndCall.selector)` to
  freeze a market's code. `setPerpImplementation` affects new markets only. Upgrades must keep the storage layout (3.6).
- **Rotation targets are verified off-chain.** `setWithdrawalController` stores the address unchecked (the zero address
  disables routing); module setters only accrue and refresh rates; `setBeacon` checks only that the new beacon is
  readable. Rotating to a broken contract is an operator error.
- **Uniswap V4 native protocol fees must remain zero.** `PoolKey.fee = 0` disables only the native LP fee; the external
  Uniswap controller can later enable directional protocol fees, in which case the contract accounting can deviate from
  the pool liquidity. It is assumed that in such cases, enough time will be provided by the Uniswap team to us so that
  the liquidity can be migrated to a new contract that handles Uniswap fees.
- **The governor's delay must be at least `MarginRatios.UPDATE_DELAY`**, otherwise swapping the module outruns the
  in-module timelock. `Perp` cannot enforce this.

## 2. Parameter constraints

These relationships are **not enforced on-chain**. Re-validate them on every deployment and every governed parameter
change.

### 2.1 Liquidation ratio vs. price-impact band

Liquidation eligibility is deliberately decided on the mark, never on the AMM price. The mark resists manipulation only
as long as arbitrage keeps the pool near it (section 2.5). Maker value is the larger of live inventory and full perp
debt, both at mark: a pool move cannot raise that value by more than it raises equity, so raw health cannot be pushed
below its at-mark level while that level is at most 100%. The nominal maker liquidation fee subtracted in the
eligibility check is computed from the maker value removed, using inventory at the mark (clamped into the range), not
from the live pool composition, so a trade cannot inflate that fee. Live equity and live value remain the health
numerator and denominator; only the fee is mark-based. The fee base can be zero; internal liquidation does not depend on
a positive reward (section 3.7). `liquidateTaker` subtracts the nominal liquidation fee (`fees.liqFee()` × closed value)
from mark-based equity, then closes through `PerpAmmLogic.swap` inside the `sqrtPriceBounds` band (mark ± δ, relaxed
only toward the mark). Swap fees and slippage come out of margin. A full close caps the paid liquidation fee at
post-close equity. A partial also reserves the worst-case cost of closing the remainder at the adverse edge of the band,
with the swap fee charged on that quote (`δ + maxSwapFee × (1 + δ)` for a short and `δ + maxSwapFee × (1 − δ)` for a
long, using the module's maximum rate plus the 1% protocol-fee cap), so a sequence of partials cannot spend that
reserve. The paid fee cannot itself mint bad debt, but any remaining shortfall goes to `accountBadDebt`. A liquidated
maker with residual exposure converts to a taker and closes through the same path later, so this constraint applies to
both sides' ratios; every maker liquidation step caps its fee at the equity above the residual's taker liquidation
buffer (full-removal residual × `takerLiqMr`; a partial removal at the same price does not change that residual; a full
liquidity removal that converts to a taker keeps a non-zero buffer), so the reward cannot consume it. The liquidation
ratio must leave enough equity that, once liquidation starts, the permitted execution loss does not create bad debt.

```text
Mark price           $100
Price-impact bound δ 10%
Liquidation ratio    5%
Position value       $100,000

Equity just above liquidation:   $5,100
Worst bounded close loss:      −$10,000
Result:                         −$4,900 bad debt
```

Required relationship, as a conservative upper bound (swap fees are charged on executed quote volume; `maxSwapFee` is
the worst-case rate from section 2.4):

```text
liquidationRatio >= δ
                  + maxSwapFee × (1 + δ)
                  + liquidationFee
                  + safetyBuffer
```

Example: `5.0% slippage + 0.5% swap fees + 1.0% liquidation fee + 1.5% buffer` requires a liquidation ratio of at least
8%. A market that wants a 5% liquidation ratio needs a band around 2%.

Re-run the check whenever δ increases, the liquidation ratio decreases, the swap-fee maximum increases, or the
liquidation fee increases. A wider band requires earlier liquidation; a lower ratio requires a narrower band.

The `δ` term is the adverse edge a caller can choose in the same transaction (section 4.14). A ratio sized for a fill at
the mark does not meet the inequality above. A gap that skips the liquidation ratio is outside this sizing.

### 2.2 Backstop ratio

`backstopMaker` / `backstopTaker` require full equity below the backstop ratio before and at or above the liquidation
ratio after `marginIn`; no swap or liquidity removal is involved. The ordering `init > liq > backstop` is enforced by
the production `MarginRatios` module. What is not enforced is the gap: backstop must become available while enough
equity remains to make takeover economical.

```text
backstop equity buffer > worst expected close costs
                       + adverse-move buffer
                       + keeper risk premium
```

The backstop ratio does not need to cover closing costs the way the liquidation ratio does, because a backstop adds
collateral instead of closing through the AMM. After a backstop, however, the position should be restored sufficiently
above the liquidation threshold, ideally to initial margin or another explicit recovery ratio. The on-chain gate
enforces only the liquidation ratio and is a floor, not a safety guarantee: a minimum-accepted backstop can be
liquidatable in the next transaction.

The backstop ratio also has a continuity lower bound, separate from the takeover buffer above. A partial taker
liquidation must improve health (`healthImproved`, measured at the pre-liquidation mark). Closing a fraction `x` of a
position with health `h` costs `c(x)` per unit of value closed: swap fees, the liquidation fee, and the execution
shortfall against the mark (negative when the AMM is on the favourable side). The remaining health is
`(h − c(x)·x) / (1 − x)`, which exceeds `h` only when `h > c(x)`. The size drops out of the condition: once health falls
below the charged swap-fee rate plus the liquidation fee (at most `maxSwapFee + liquidationFee`), every partial
liquidation reverts with `HealthNotImproved`, whatever its size.

If the backstop ratio sits below that cost and the full close is outside the price-impact band (section 4.1), no action
is available in between:

```text
backstopRatio  <  health  <  maxSwapFee + liquidationFee + execution shortfall

full close    → PriceImpactTooHigh
any partial   → HealthNotImproved
backstop      → NotLiquidatable
```

The position then waits on the price. A recovery restores it; a further decline carries it into the backstop range with
less equity; a gap carries it into negative equity, where backstopping is uneconomic. Validate:

```text
backstopRatio >= maxSwapFee
               + liquidationFee
               + smallSliceShortfall
               + keeperRiskPremium
```

`smallSliceShortfall` is the execution loss against the mark of the smallest liquidation keepers will submit, in the
thinnest book the market is expected to run with. The premium keeps takeover profitable where the two ranges overlap: a
backstopper who then closes keeps roughly `health − closing cost` of the position's value. Section 2.1 requires the
liquidation ratio to exceed `maxSwapFee + liquidationFee`.

```text
Thin book, swap fee 2.12%, liquidation fee 1%:

liq 5%, backstop 2%   health 2.5%–3.2%   no action (full close, partials, and backstop all revert)
                      health 3.5%        only 1% slices pass

liq 6%, backstop 4%   health 2.5%–3.5%   backstop available
                      health 3.5%–5.5%   partial liquidation available
```

Re-run this check whenever the backstop ratio decreases or any input to `maxSwapFee` or the liquidation fee increases.

Even when a market meets this bound, accrued fees can leave a taker with negative settled cash while unrealised gains
keep equity positive. A partial close by the owner or a liquidator reverts with `NegativeMargin` if it would leave cash
negative. The price-impact band can block a full liquidation while equity remains above the backstop threshold. The
owner can cover the cash shortfall with a USDC deposit if the TVL cap allows it and the position passes its health
check.

### 2.3 Expected index range vs. the AMM price domain

The AMM's hard price domain is `1e-6`..`1e6` (`MIN_SQRT_PRICE_X96`..`MAX_SQRT_PRICE_X96`). PerpCity assumes each
market's expected index range, including its maximum EMA premium and price-impact configuration, stays materially inside
that domain. If the full mark-relative band crosses a hard boundary while the pool rests there:

- movement toward the mark is physically impossible;
- movement away from the mark is rejected by the asymmetric price-impact rule;
- taker reductions and liquidations may be blocked; and
- backstopping can transfer or recapitalise the position but cannot unwind the blocked exposure.

Validate for every deployment and parameter update:

```text
expectedMaxIndex × (1 + maxPremiumRatio) × (1 − priceImpactBound) < maximum AMM price
expectedMinIndex × (1 − maxPremiumRatio) × (1 + priceImpactBound) > minimum AMM price
```

PerpCity will not deploy markets whose expected range approaches these boundaries without additional market-specific
index limits. Breaching this assumption is a configuration and operational risk; the validation is not a protection
against a hostile trusted module.

### 2.4 Worst-case swap fee

Sections 2.1 and 2.2 budget for the largest total swap-fee rate the market can charge, not the typical rate. The LP fee
peaks when the market is volatile, which is when positions reach the liquidation and backstop ranges.

```text
maxSwapFee = creatorFee
           + insuranceFee
           + lpStartFee × lpMaxFeeMultiplier / 1e6
           + MAX_PROTOCOL_FEE (1%)
```

- The protocol fee is set by the `ProtocolFeeManager` owner, not the market, and anyone can apply a new value with
  `syncProtocolFee`. Budget `MAX_PROTOCOL_FEE` unless the protocol fee is committed lower.
- `Fees` setters take effect immediately; `MarginRatios` changes wait `UPDATE_DELAY`. Raising any fee input breaks
  sections 2.1 and 2.2 until the ratios catch up. Schedule the ratio increase first and raise the fee only after it
  executes; lower ratios only after a fee reduction is in place.
- `Fees` accepts module fees up to `1e6 − MAX_PROTOCOL_FEE` in total, so its validation does not keep a configuration
  inside these bounds.

The standard `Fees` module prices each swap separately. It uses the starting AMM spot price and EMA for every segment,
along with each segment's active liquidity. Splitting a trade toward the EMA can lower the volatility surcharge on later
swaps, so a trader can pay less in LP fees for the same price path.

A configuration that satisfies sections 2.1, 2.2, and 2.4:

```text
Price-impact bound δ        2%
LP start fee                0.50%, multiplier 1.5 → 0.75% max
Creator + insurance fee     0.11%
Protocol fee (budgeted)     1.00%
maxSwapFee                  1.86%
Liquidation fee             0.50%

Backstop     >= 1.86 + 0.50 + 0.3 shortfall + 1.0 premium        ≈ 3.7%   → 4%
Liquidation  >= 2 + 1.86 × 1.02 + 0.50 + 1.5 buffer              ≈ 5.9%   → 7%
Initial                                                                   → 10%
```

### 2.5 Mark manipulation and the EMA window

The mark is the index plus the EMA premium of the pool price over the index, clamped to `maxPremiumRatio` of the index.
Each swap's price-impact band is centred on the mark, so a trader who keeps buying to the top of the band, or selling to
the bottom, drags the pool EMA, and with it the mark and the band, by roughly the band's width per EMA window:

```text
time to move the mark by x  ≈  emaWindow × ln(1 + x) / priceImpactBound
```

PerpCity assumes arbitrageurs trade the pool back toward the mark whenever it moves away; that is what keeps the mark
manipulation-resistant. Without them, dragging the mark pays: the manipulator liquidates positions first and sells into
their forced closes. In a test with a 10-minute EMA window and no arbitrage, a 10x short became liquidatable after 4
minutes with a 10% band and after 26 minutes with a 2% band, and the manipulator ended with a profit of 5.5% and 2.3% of
the liquidated notional.

Size each market so a manipulation outlasts the arbitrage response:

```text
emaWindow × ln(1 + liquidationBuffer) / priceImpactBound  >>  arbitrage response time

liquidationBuffer = takerInitialRatio − takerLiquidationRatio − liquidationFee
```

- With a 2% band and a 2.5% buffer, an hour of resistance needs an EMA window of about 50 minutes.
- `maxPremiumRatio` bounds how far the mark can leave the index when arbitrage fails. At or below the liquidation
  buffer, moving the pool alone cannot make a newly opened maximum-leverage position liquidatable; the index has to move
  too. A larger clamp lets the pool, rather than the index, decide liquidations.
- The owner changes the window through `setEmaWindow` without a delay; shortening it weakens this bound at once.

### 2.6 Initial-to-liquidation gap vs. liquidation fee

Admission reserves nothing for the liquidation fee; liquidation eligibility subtracts it. For makers and takers:

```text
initialRatio − liquidationRatio >= liquidationFee
```

Otherwise a position admitted at the initial ratio is immediately liquidatable, and any caller collects the fee. Widen
the gap before raising the fee, and lower the fee before narrowing the gap (section 2.4).

## 3. Operational requirements

### 3.1 Periodic `touch()`

`touch()` runs `accrue` then `refreshRatesAndEmas`, and reverts while the beacon observation is older than `latency`.
Accrual is lazy: an idle interval settles at the previously cached rates and mark, however many beacon updates it spans.
PerpCity must operate an independent keeper or cron job that:

- calls each active market at a configured maximum interval even with no trading activity;
- uses multiple independent executors where practical;
- monitors `rates.lastTouch` and alerts before the interval is breached;
- alerts separately when beacon reads or rate refreshes revert; and
- publishes the configured cadence as a market trust assumption.

Because `touch()` is permissionless, anyone can add checkpoints to make a funding rate change apply sooner. Extra
checkpoints only move funding toward its continuous value, and the difference is bounded by the rate change times the
time between checkpoints. The configured maximum interval must therefore be short relative to `emaWindow` (e.g. 5
minutes for a 1-hour window).

Touching bounds the unobserved period; it cannot pin the timestamp at which an external beacon report changed, and a
report submitted just before `touch()` is still observed across the whole elapsed interval. Oracle freshness, deviation
checks, bounded mark pricing, and same-block protections remain required.

### 3.2 Checkpoint in-module parameter changes atomically

Swapping a module address goes through `Perp`, which accrues under the old module and refreshes under the new one. The
in-module setters on `Fees`, `Funding`, `Pricing`, and `PriceImpact` are immediate and never call into `Perp`, so the
cached `rates` keep the old parameter until the next accrual, and the elapsed interval then settles at the old rate.
Rate-affecting parameter updates must be batched into one governance transaction or multisig batch:

```text
Perp.touch()            // settle the elapsed interval under the old parameter
module.setParameter()   // change the configuration
Perp.touch()            // refresh the cached rate under the new parameter, no elapsed time accrued
```

`MarginRatios` needs no sandwich: ratios are read live at every gate, which is why that module is timelocked instead.

### 3.3 TVL cap is a blast-radius control

`_checkTvlCap` runs on every fresh USDC ingress:
`totalMargin + insurance + creatorFees + protocolFees + amount ≤ tvlCap`. Escrowed withdrawal claims count as already
exited, and an exceeded cap never forces exits. The on-chain cap is not the cap normal users face: the product flow
enforces tighter per-user and per-market admission limits off-chain, and the contract cap bounds accounted TVL if the UI
is bypassed, leaving headroom for direct deposits and rescue actions. Off-chain monitoring tracks usage to avoid
denial-of-service against the cap.

### 3.4 Timely intervention before fee-debit insolvency

Funding, utilization payments, LP fees, and trading PnL settle lazily. Profitable counterparties may withdraw gains
before the losing position closes and its deficit reaches `accountBadDebt` (section 4.3).

A taker liquidation executes its closing swap, credits the applicable fees to `feeFund`, then calls
`removeSwapFeesFromMargin` before `accountBadDebt`. If earlier settlements leave `totalMargin` below the closing swap's
`feeFundFeeAmt`, the checked subtraction reverts the entire transaction before insurance can cover the deficit, even
when the insurance balance would be sufficient.

PerpCity accepts this delayed-intervention risk. Supported markets require:

- independent liquidators continuously monitoring positions and submitting liquidation as soon as eligible;
- liquidation ratios covering maximum swap fees, permitted price impact, liquidation fees, and a safety buffer (section
  2.1);
- a backstop threshold that leaves takeover economical after closing costs and keeper compensation, and that sits above
  the partial-liquidation cost (section 2.2);
- independent backstoppers adding collateral before counterparties' settlements leave too little `totalMargin` for the
  forced-close fee debit; and
- keeper availability and transaction inclusion allowing at least one liquidation or backstop before `totalMargin`
  becomes insufficient for the forced-close fee debit.

Withdrawal controls delay payouts to recipients, but queued funds leave `totalMargin` immediately. They do not extend
the window before closing-fee accounting can fail.

`backstopTaker` adds fresh margin without a closing swap or swap-fee debit. A successful backstop restores the position
to at least the liquidation ratio and transfers ownership; the recipient can then attempt a normal close. Insurance
alone does not guarantee liquidation liveness.

### 3.5 Size the withdrawal controller as the loss bound

Accounted USDC payouts from `Perp` go through `releasePayout` and the market's `WithdrawalController`, so if the
contract accounting is ever wrong, the controller is what bounds the outflow. A payout within the bucket leaves
immediately; a larger one is escrowed in full as a claim and released after `challengeWindow` unless the guardian pauses
it. `createPerp` accepts any `WithdrawalConfig`, and a large capacity or short window provides no protection.

Governor-only `claimSurplus` bypasses these controls for unaccounted USDC. Its safety depends on accurate accounted TVL;
it leaves margin, bad debt, and fee buckets unchanged and reverts when there is no surplus. For every market:

```text
capacity + refillPerSecond × challengeWindow  <=  loss the market accepts before the guardian acts
challengeWindow                                >=  guardian's worst-case detection and response time
```

- Alert on `ClaimCreated` above a size threshold and on sustained instant payouts near the refill rate.
- Keep the guardian (the market owner), which also authorizes upgrades, on a multisig; never renounce ownership, which
  removes the guardian and freezes the code.
- Once a market is set up, consider `abdicate(setWithdrawalController.selector)` so the controller cannot be replaced or
  set to the zero address, which disables routing.

### 3.6 Upgrades only append to `PerpStorage`

A market keeps its storage across upgrades, so a new implementation must read every existing slot exactly as the
deployed one does. `Perp` declares its identity fields first and `PerpStorage` (`_s`) last, which makes the end of
`PerpStorage` the only place the layout can grow. The rule applies once the protocol is live: until the first production
deployment the layout can still be reshaped freely, and the snapshot is taken from what is deployed. For every `Perp`
version after that:

- New state goes at the end of `PerpStorage`. Never insert, reorder, retype, or remove a field in `PerpStorage` or in a
  struct nested in it, never declare a `Perp` state variable after `_s`, and never add a base contract with sequential
  storage.
- A new module is a new field at the end of `PerpStorage`, read as `s.newModule` with its own governed setter. It is not
  added to `Modules`: that struct fills the first slots of `PerpStorage`, so a seventh member would shift `positions`
  and every field after it onto the wrong slots.

```text
struct PerpStorage {
    Modules modules;                    // slots 0-5, frozen
    mapping(uint256 => Position) positions;  // slot 6
    ...
    UtilizationBand utilizationBand;    // last deployed field
    INewModule newModule;               // appended here, never inside Modules
}
```

### 3.7 Liquidation policy

PerpCity operates an internal liquidator for the markets it maintains (section 1). It continuously monitors positions
and submits liquidation as soon as eligible and executable, regardless of profitability. It liquidates even when the
liquidation fee is zero or does not cover transaction costs; a zero reward alone is not a reason to leave a position
until backstop forfeiture.

A maker liquidation can deliberately pay zero: when the mark is at or above the range's upper tick and perp debt
determines maker value, removing USD inventory need not reduce that value, so `makerMarkLiqFeeBase` can be zero. If a
partial removal leaves health unchanged, it reverts with `HealthNotImproved`; the internal liquidator removes all
liquidity when that action is executable. Any residual perp exposure converts to a taker owned by the same user and is
liquidated further only when the taker liquidation conditions hold.

The policy relies on the existing operational assumptions:

- Timely monitoring, keeper availability, and transaction inclusion must allow intervention before fee-debit insolvency
  (section 3.4). Third-party liquidation incentives alone are not relied on.
- Normal liquidation is the first stage; backstop is the second (section 4.1). Backstop thresholds must still leave
  takeover economical (section 2.2), and takeover forfeits the owner's rights (section 4.2).
- Execution remains subject to capacity, price-impact, and health-improvement checks (section 4.1). Operations may
  supply replacement liquidity for rounding-related capacity failures (section 4.8) or restore in-band depth (section
  4.10); these interventions do not guarantee an executable close.

## 4. Intended behaviours

Each item below is a deliberate design choice. Reports that describe it as a bug are out of scope.

### 4.1 Liquidations can be blocked

- **Maker liquidations** revert with `LongCloseCapacityExceeded` / `ShortCloseCapacityExceeded` when removing the
  liquidity would leave taker open interest without physical close capacity. Physical close capacity counts each range's
  liquidity at any price, so it guarantees that open interest can be filled somewhere in the pool, not that a close fits
  inside the band.
- **Taker liquidations** revert with `PriceImpactTooHigh` when the forced close would leave the band.
- **Corrective swaps** can exceed the gas limit for a single transaction. If the AMM price starts outside the normal
  band around the mark, `PerpAmmLogic.swap` lets a trade toward the mark cross the gap and reach the far edge of the
  band. V4 crosses the ticks, and Perp visits them again to update fees and maker funding. A full short liquidation also
  scans the available liquidity before the swap. Operators should use gas benchmarks to set alerts for the distance to
  the band and the number of initialized ticks the swap would cross.
- **Partial taker liquidations** revert with `HealthNotImproved` when health is below the closing cost of the requested
  slice. Smaller slices carry less execution shortfall, but once health is below the charged swap-fee rate plus the
  liquidation fee no size passes (section 2.2).
- **Taker liquidation eligibility depends on the requested size.** `liquidateTaker` subtracts the fee for the requested
  amount before comparing with the liquidation ratio, while `previewPosition.liquidatable` uses the full-size fee.
  Between `liquidationRatio` and `liquidationRatio + liquidationFee`, only sizes whose fee takes health below the ratio
  are eligible; if all of them would leave the band, the position waits until health falls below the liquidation ratio.
  While section 2.1 holds, this delays liquidation and does not trap the position.

PerpCity accepts this because a backstop resolves the position in place, with no swap and no liquidity removal, so an
unhealthy position never requires an unbounded forced swap. Normal liquidation is the first-stage resolution; backstop
is the second stage and must be reachable while enough equity remains to incentivise it (section 2.2). The two stages
overlap only if the backstop ratio clears the partial-liquidation cost; a market that breaches the section 2.2
continuity bound has a health range with no available action, which is a configuration error, not accepted behaviour.

### 4.2 Backstop forfeits the owner's rights

Once full equity falls below the mark-based backstop ratio, the owner forfeits the position. Anyone may call
`backstopMaker` / `backstopTaker` with `marginIn` and a `positionRecipient`; ownership is reassigned after the
accounting succeeds. There is no cooldown: the recipient may close immediately and keep all residual value, including
value arising from mark/AMM divergence.

### 4.3 Bad debt and settlement ordering

- **Position health uses nominal equity.** Every gate calls `isHealthy(margin + pnl, value, ratio)` with no haircut. Bad
  debt is a market-level claim impairment, not a position-specific loss, and haircutting health would trigger
  liquidations without changing the market's aggregate deficit. The haircut is applied once, in `transferMargin`, when a
  payout leaves: `socializeLoss` withholds `badDebt / (totalMargin + badDebt)` of the amount and retires that much debt.
- **Settlement ordering is a known, bounded risk.** Liquidity is pooled and bad debt is recognised lazily, in
  `accountBadDebt`, when an insolvent position is closed or liquidated. A profitable position may settle before the
  corresponding loss is recorded, so earlier payouts take priority over later claims. `totalMargin` bounds payouts to
  accounted collateral but does not remove this ordering risk. Once recorded, the loss is socialised consistently across
  all subsequent payouts. Maker margin requirements, capacity and price-impact limits, permissionless liquidation and
  backstop, and the withdrawal rate limiter reduce the probability and bound the outflow.
- **UI restrictions during bad debt are policy, not a contract requirement.** PerpCity may block new or risk-increasing
  actions in the UI and display the current haircut. Direct callers who enter while bad debt exists knowingly accept the
  impaired payout claim.

### 4.4 Fee accounting under bad debt

- **Fees are socialised once, at accrual.** `accrueSwapFees` haircuts the creator and protocol portions of every swap
  fee against the bad debt outstanding at that moment and credits only the remainder to `feeFund`;
  `removeSwapFeesFromMargin` removes exactly that remainder from `totalMargin`, making it a finalised claim.
  `collectCreatorFees` / `collectProtocolFees` zero the bucket and pay it through `releasePayout` with no second
  haircut. Bad debt created later does not retroactively impair the claim, so its value does not depend on collection
  timing.
- **Fees are not first-loss insurance.** Creator, protocol, and LP swap fees are mandatory execution costs charged
  before a position's final equity is determined. `accountBadDebt` receives equity already net of those fees and records
  the full shortfall. Clawing back finalised fees on an insolvent forced close would make fee recipients act as
  first-loss insurance; that role belongs to the insurance reserve, with any uncovered remainder socialised as bad debt.
- **Insurance repays bad debt after fee socialisation.** Within the same `accrueSwapFees` call, the insurance portion
  goes through `creditInsurance`, which repays outstanding debt dollar-for-dollar before rebuilding the reserve. This
  ordering is conservative for market solvency and preserves fee conservation. Insurance-first ordering would be an
  alternative economic allocation, not a security fix.

### 4.5 Positive PnL and risk

The initial-margin branch of `_checkActionHealth` uses `admissionEquity = settledMargin + min(pnl, 0)`, so unrealised
profit can never fund new exposure or any withdrawal. A withdrawal must meet the live initial-margin check and cannot
use the repair branch. The repair branch (no new exposure and no withdrawal) uses full signed equity, so positive PnL
may continue backing residual risk during a pure reduction or deposit, including dust short backing after a
maker-to-taker conversion.

Taker adjustments keep that rule honest by moving quote into margin before the gate (`PerpLogic._foldedQuote`, emitted
as `QuoteFolded`): a flip folds the realized PnL of the closed leg, a partial reduce or partial liquidation folds the
loss its closed slice locks in, and an increase whose fill and existing leg disagree in sign at the mark folds the
losing side's mark PnL. Folds never change equity, liquidation eligibility, or close payouts. Three consequences are
intended:

- The increase fold treats a mark loss as realized. A later recovery does not reverse it, so admission can stay stricter
  than a fresh position's until a full close resets the basis. It is never looser, and reductions and deposits keep the
  repair branch.
- The reduce fold is capped at margin so an underwater position can still reduce. The part above margin stays in the
  quote leg; with the price-impact band below the taker liquidation ratio, that only happens to a position that is
  already liquidatable.
- Folds lower stored margin, so a later partial liquidation can revert with `NegativeMargin` in states where the
  unfolded split would proceed. Full liquidation settles on equity and is unaffected.

### 4.6 Beacon semantics

- **`updatedAt` is the on-chain processing time.** `StandaloneBeacon` and `MemberBeacon` stamp `block.timestamp` when an
  update is processed, not when the price was signed; `CompositeBeacon` reports the oldest constituent. This is a
  conscious choice, and `latency` is measured against it.
- **A malicious outgoing beacon can grief `setBeacon`.** The new beacon is validated with `SafeBeaconIndex.read`. The
  outgoing beacon is read through a `staticcall` to `readBeaconIndex`; any failure, including short or malformed return
  data, falls back to the incoming index and emits `BeaconRecoveryUsed`. The outgoing beacon still receives almost all
  forwarded gas and can burn it, leaving only the EIP-150 reserve for accrual and migration. Because that requires a
  malicious beacon installed by the market's own governor, it is out of scope.
- **Beacon migration timing can move the mark.** `setBeacon` accrues the idle interval at the outgoing index while that
  beacon is fresh and at the incoming index once it is stale, leaving different index EMAs. Anyone can execute the
  matured timelock operation, so the executor picks the second, and with it the mark and liquidation eligibility. The
  market creator is trusted to rotate beacons responsibly, for example by batching `touch()` before `setBeacon` so no
  interval is left to accrue.

### 4.7 Withdrawal bucket can be exhausted by recycling collateral

`requestPayout` debits `rateLimit.available` on every instant payout, and the bucket refills linearly at
`refillPerSecond` up to `capacity`. Deposits go through `transferMargin` and never touch the controller, so a healthy
position owner can repeatedly deposit, withdraw the same margin, and reuse the returned USDC to drain availability. This
cannot take other users' funds; it can cheaply force unrelated withdrawals into the delayed claim path and continuously
consume refill capacity. Accepted as a liveness cost of the rate limiter.

### 4.8 Accumulated V4 rounding dust can block the last maker's exit

Every V4 liquidity change can round token0 against the maker: additions round the amount paid up and removals round the
amount returned down. Repeated partial removals, additions, or liquidations can therefore accumulate a residual perp
balance even when the maker did not deliberately take that exposure. The residue is bounded per liquidity change, but
not by one fixed atom across the lifetime of a position.

Funding reads the raw perp balance, so this residue pays and receives funding with the rest of the position. The
correction is shared by raw liquidity, so a cheap range below the pool price can receive most of a credit while holding
no perps. The same rounding gap is worth more at higher prices.

The same dust affects every full exit, not only the last maker's. An `adjustMaker` call that removes all liquidity
usually converts the position into a taker holding a few wei of perps and the remaining margin. Conversion requires at
least `MIN_OPENING_MARGIN`, so the call cannot also withdraw the whole margin; a separate `adjustTaker` that closes the
dust releases the rest. Integrators should bundle the two calls or close converted dust positions automatically.

After all maker liquidity is removed, a nonzero residual converts to a taker and remains subject to the normal physical
close-capacity check. Because the exiting maker's close capacity is removed first, the last maker on that side may
revert with `LongCloseCapacityExceeded` / `ShortCloseCapacityExceeded`; the same can happen during a full maker
liquidation. PerpCity accepts this liveness edge case rather than adding a separate rounding ledger or forgiving a fixed
amount that cannot cover an arbitrary number of liquidity changes.

Operations may supply replacement maker liquidity, including from a PerpCity-controlled position, to provide sufficient
physical closing depth. This does not guarantee an exit: voluntary conversion must still meet taker admission
requirements, and the subsequent close must pass normal execution checks. In the rounding-only case described here, the
residual exposure consists of accumulated rounding dust.

### 4.9 Residual exposure stays on the maker accounting path while liquidity remains

A maker may retain directional perp exposure large relative to its remaining liquidity. There is no minimum remaining
liquidity or maximum residual-exposure ratio. While `maker.liquidity != 0`, that exposure is excluded from taker open
interest and pays no taker utilization fees. Maker funding, valuation, margin-health, and capacity rules still apply.

Removing the final liquidity unit converts any nonzero residual exposure into a taker position. It then enters taker
open interest and utilization accounting, subject to physical close-capacity checks; voluntary conversion must also
satisfy taker admission requirements. Conversion can revert if the remaining market cannot support the exposure.

Retaining negligible liquidity to remain a maker, avoiding taker utilization fees on that residual, and conversion
rejected by these capacity checks are accepted consequences of this classification. Broken accounting conservation,
unauthorized value extraction, or bad debt outside an explicitly accepted capacity or liquidation-liveness constraint
remain in scope.

### 4.10 A side with no in-band depth pays the maximum utilization fee

Utilization capacity is recomputed at every rate refresh from pool liquidity inside the price-impact band: long capacity
is the perp depth between the price and the band's lower edge, short capacity the depth up to its upper edge. Only that
liquidity earns utilization fees. Fees on open interest above it accrue to the utilization reserve, which is credited to
insurance, after repaying bad debt, when the taker's position settles.

When a side has no in-band depth, its utilization is 100%, and takers on that side pay the fee curve's maximum rate, all
of it to the reserve. This is deliberate: the maximum rate is the signal that brings closing liquidity back, and the
first maker to add in-band depth on that side receives the fees from then on.

Accepted consequences:

- Takers on a side without in-band depth pay the maximum rate even when they cannot reduce, because every close would
  leave the band (section 4.1). `Fees` caps the curve at 100% of notional per day; the deployment script's curve reaches
  9.1% per day, enough to consume a 10x position's margin in about a day.
- In-band depth can disappear because makers withdraw or because the price moves away from their ranges. Physical close
  capacity counts liquidity at any price (section 4.1), so out-of-band liquidity lets in-band makers withdraw while
  takers are open. Below the price this is cheap: a range near `MIN_TICK` holding 5 USDC adds millions of perps of long
  close capacity.
- An index move can also carry the band away from the pool price. The band is centred on the mark, which follows the
  index at once, while the pool price moves only with trades. When the pool price is outside the band, both sides have
  zero capacity, and every taker, long and short, pays the maximum rate until a trade brings the price back inside. A
  narrower price-impact band (section 2.1) makes this more frequent: with a 2% band, a 2.5% index move is enough.
- The reserve receives the fees; no maker or keeper profits from the gap.

Known issue, under discussion: capacity is split at the pool price, which trades can move. A trader can buy through thin
depth on one side until its own range is that side's only in-band depth, raising that side's rate to the maximum and
collecting the fees as its maker. See [#358](https://github.com/StrobeLabs/perpcity-contracts/issues/358).

Operations should alert when a side's in-band capacity reaches zero while that side has open interest, or when the pool
price leaves the band, and may supply in-band liquidity or trade the price back, including from a PerpCity-controlled
position (section 4.8).

### 4.11 Utilization upkeep gas grows with the ticks in the band

Every action recomputes capacity by walking the initialized ticks between the pool price and each edge of the band. The
first action in a block after time has passed also distributes utilization rewards along the same walk, writing each
crossed tick twice. Gas therefore grows with the number of initialized ticks in the band, and anyone can add ticks with
minimum-margin ranges, recovering that margin when they close.

The band's width bounds the cost. With 64 narrow ranges in a 10% band, the first action in a block uses about 2.2M gas
and later actions in the same block about 0.6M, against about 0.2M and 0.1M with none: a few cents per action on
Arbitrum at its usual gas price, and well below the block gas limit, so liquidations stay executable. A narrower band
admits fewer ticks and costs proportionally less.

### 4.12 The guardian is trusted with escrowed payouts

The market owner is the withdrawal controller's guardian. Without any delay it can pause releases or lower the rate
limit to zero, which escrows every new payout as a claim; pause a claim; and reduce a paused claim, with `reduceClaim`
paying the removed amount to the owner. The guardian can therefore redirect any payout made while it is escrowing them,
and a compromised owner key has the same power, and can also replace the market's code (section 1). The governor can
unpause claims and releases but cannot recover a reduced amount.

Escrow also moves USDC out of `Perp` when the claim is created, not when it is released. A claim created through an
exploit can empty the market's USDC, after which every payout, including those within the bucket, reverts until funds
return. Reducing that claim pays the owner, not the market; the owner restores liquidity by transferring the recovered
USDC back to `Perp`. The owner is the market's recovery agent.

### 4.13 A full close cannot also withdraw margin below the minimum

`adjustTaker`, `adjustMaker`, and `moveMaker` enforce `MIN_OPENING_MARGIN` on existing positions when `marginDelta` is
negative. When adding margin or leaving it unchanged, a position can stay below the minimum if it passes the action's
health checks. Actions that increase risk must meet initial margin. Every `moveMaker` call must also meet initial
margin.

A close through `adjustTaker` or `adjustMaker` with a negative `marginDelta` must meet the same minimum. It reverts with
`MarginTooLow` if too little margin would remain, even though closing pays out the equity. Integrators should close with
`marginDelta = 0` to receive that payout.

### 4.14 A taker liquidation may fill at the adverse edge of the band

`liquidateTaker` takes no caller price limit. In the same transaction the caller can sell into a long, or buy into a
short, up to the adverse edge, liquidate, and trade back, as long as the forced close finishes inside the band. Partial
closes use the same swap. The toward-mark relaxation does not apply while the pool is already inside the band, so it
does not stop this fill.

While section 2.1 holds and liquidation starts at the liquidation ratio, the loss comes out of the position's equity.
Trading a stale favourable price back to the mark before liquidating is ordinary arbitrage (section 2.5).

A gap can leave health below the liquidation ratio before a liquidator acts. The position may already be insolvent at a
mark fill. The adverse fill costs about `δ` of the closed notional more than that mark fill, and section 2.1 no longer
guarantees that equity covers it. On a full close, `accountBadDebt` spends insurance first and socialises only the
uncovered deficit (section 4.3). A partial close with negative net margin reverts with `NegativeMargin` instead of
recording bad debt; if net margin stays nonnegative but the partial close does not improve health, it reverts with
`HealthNotImproved`. PerpCity accepts the extra shortfall. A market reduces it by narrowing `priceImpactBound` and
re-running section 2.1. Direct callers are not bound by off-chain admission limits (section 3.3).

Maker liquidation removes liquidity and does not take this swap. Residual taker exposure is closed later by
`liquidateTaker`.

### 4.15 A full short liquidation writes off what the book cannot fill

V4 rounds each swap segment in the pool's favour, so the physical ledger's short-close depth can exceed what the book
fills. A full short liquidation therefore stops at the top of the in-band book and closes the unfilled remainder at mark
through `accountBadDebt`, but only while the ledger still covers the pool's real above-price inventory; otherwise it
reverts `PriceImpactTooHigh` (section 4.1). Voluntary closes stay all-or-nothing.

A full short liquidation can therefore leave collateral permanently accounted to nobody. The write-off charges the
unfilled remainder to the position at mark, but nothing is on the other side of that charge: the atoms it stands for are
V4 rounding dust that no maker can withdraw. The amount the owner's payout loses stays in `totalMargin` with no
claimant, and `claimSurplus` cannot recover it because it is accounted TVL. If the position's equity cannot cover the
charge, the excess consumes insurance and then becomes bad debt (section 4.3). The remainder is bounded by the ledger's
accumulated rounding, which grows with every swap step, so it can exceed a few atoms.

### 4.16 Fragmented liquidity can exhaust collateral on a close

`previewPosition` computes equity and health at the mark. V4 rounds base input up and quote output down in each segment
of an exact-input long close. Fragmented liquidity can add about one perp atom of loss per crossed range, valued at the
execution price. Fees and price impact add to this cost. A small position at a high price can meet initial margin and
still lack enough collateral to close. A voluntary close then reverts with `NegativeEquity` and leaves the position
open.

Integrations should simulate the full close with rounding, fees and price impact. Warn the owner if the expected cost
exceeds the available collateral. The owner may need to add USDC or wait for prices or liquidity to change.
