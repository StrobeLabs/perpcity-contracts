# Feature-Necessity Audit

Assessment of the pre-audit baseline's feature surface: what the mechanism actually
requires, what each feature costs in findings and coupling, and a keep/simplify/remove
recommendation. Findings attribution is from `taxonomy.md`; all code claims are verified
against the `4bbe554` tree.

## Summary

| Feature | Findings drawn | Verdict |
|---|---|---|
| Beacon + pricing seam | 3 High seam-contract, 3 High module-internal | **Keep pluggable, harden defensively** (tier 1) |
| Fees / Funding / MarginRatios | no seam-contract finding above Low | **Keep pluggable, range-check config** (tier 2) |
| `ModuleRegistry` | 3 | **Enforce with revoke, or delete** — not advisory (tier 3) |
| Module implementations living in `test/` | `rd3-M-01` + the whole scope gap | **Move back into `src/`** |
| Homegrown timelock | 5 | **Replace** with `TimelockController` |
| ERC721 positions | 5 (all Low/Info) | **Keep** — fix authorization semantics instead |
| Per-market metadata / `tokenURI` | 4 | **Keep**, validate at the setter |
| `PerpGuardHook` | 0 (unreviewed) | **Keep** + assert its own permission bits |
| `AccountingToken` (two clones) | 0 (unreviewed) | **Keep** — design is structurally sound |
| `unlockCallback` settlement | 1 (informational) | **Keep** — every branch verified balanced |

The pluggable-module architecture is worth keeping. What it lacks is a seam that bounds
what a module can do — and that seam is precisely what makes per-module audits possible.
The NFT hypothesis does not survive contact with the code.

---

## 1. Pluggable modules — KEEP, hardened in three tiers

The design intent is sound: iterate on modules after the audit, and audit a new module on
its own later. Both goals are achievable. Neither is achievable *today*, and the findings
data says exactly why.

### What the seam analysis found

All 123 in-scope findings were adjudicated on whether seam hardening would fix them
(`seam_class` in `findings.csv`):

| Class | Critical | High | Medium | Low | Info | Total |
|---|---|---|---|---|---|---|
| `seam-contract` — consumer doesn't bound a module return | 0 | 3 | 3 | 4 | 4 | **14** |
| `seam-lifecycle` — swap / config / registration | 0 | 1 | 5 | 5 | 2 | **13** |
| `module-internal` — bug inside a module's own math | 0 | 3 | 0 | 1 | 4 | **8** |
| `consumer-internal` — PerpLogic's own arithmetic | 3 | 9 | 22 | 12 | 17 | **63** |
| `unrelated` | 1 | 5 | 7 | 5 | 7 | **25** |

**27 of 123 findings (22%) are seam-attributable, and none of them is a Critical.** All
four Criticals are consumer-internal or unrelated, and 12 of the 25 Critical/High findings
are consumer-internal — PerpLogic ordering and accounting that a perfectly validated seam
leaves untouched. Hardening is worth doing; it must not displace the settlement waterfall,
the accrual collapse, or the margin-gate rework, which is where the severity actually is.

Two results shape the tiering:

**The 14 `seam-contract` findings are not modules returning wrong values.** Every one is a
module permitted to hold a *degenerate config* that `PerpLogic` consumes unbounded — a
`liqFee` of 100%, a zero price-impact band, a zero backstop ratio, aggregate fees reaching
90%, an out-of-domain beacon index. Bounding a config range is far cheaper than validating
behavior, which makes this tractable.

**The severity splits cleanly by module.** All three `seam-contract` Highs sit on the
beacon/pricing side (`rd1-H-10` freshness, `rd3-H-02` relayed extreme report, `rd3-H-09`
mark-vs-executable divergence), and all three `module-internal` Highs are inside the pricing
and price-impact modules (`rd2-H-01`, `rd3-H-05`, `rd3-H-08`). `IFees`, `IFunding` and
`IMarginRatios` produce **no `seam-contract` finding above Low** — their returns are consumed
correctly, and the defects near them are PerpLogic ordering.

### Why isolated per-module audits don't work yet

Not one of the 12 findings in the *trusted module configuration surface* cluster is a bug
inside a module's math. Read the phrasing the auditors used: "the Fees module lets `liqFee`
be 1e6, **and Perp consumes that rate without capping it**"; "a MarginRatios module returning
`backstop = 0` permanently disables backstop rescue, **because `isHealthy`...**". These are
consumer-side findings. An isolated module audit would have caught none of them, because a
module's blast radius is currently unbounded — so reviewing a new module necessarily drags
`PerpLogic`'s consumption of it back into scope.

Bound the outputs and that inverts: the module's worst case becomes enumerable, and the
isolation you designed for becomes real rather than nominal. The 8 `module-internal` findings
(3 of them High) show there *is* genuine review value in the modules with real logic.

### Tier 1 — beacon and pricing: defensive seam

These carry every High. They need real machinery, not a range check:

- One `readIndex()` seam: try/catch around `index()`, staleness bound from an `IBeacon`
  observation timestamp, clamp to a configured `[minIndex, maxIndex]`, checked `toUint128`.
  On failure return the last accepted index and flip the market reduce-only.
  Closes `rd1-H-10`, `rd3-H-02`, `rd3-M-02b`, `rd1-L-12`, `rd2-L-14`.
- A mark-versus-executable-price divergence bound at the consumption point (`rd3-H-09`).
- `setBeacon` accrues against the cached index, never the outgoing beacon — getting this
  backwards is what made commit `89699b5` spawn `rd3-M-12`.

**`IPricing` deserves a stricter change process than the others even while staying
pluggable.** Iterating on the mark-price formula is legitimate research, but the same
function decides every liquidation, so swapping it is never an isolated change. Its current
production formula puts 50% weight on the manipulable live spot — the mechanism behind the
critical `rd3-C-02`.

### Tier 2 — fees, funding, margin ratios: range-checked config

No `seam-contract` finding above Low. These need constructor/setter bounds, not runtime
defense:

- aggregate swap fees ≤ 1e6 **including `env.protocolFee`**, which the `IFees` invariant
  explicitly excludes today (`rd3-L-03`, `rd3-I-13`)
- `liqFee` capped well below 1e6 (`rd3-I-04`)
- `0 < backstop < liq < init ≤ 1e6` (`rd3-I-14`), and re-read live rather than snapshotted
  onto `Position` (`rd2-L-07`)
- `|funding|` clamped
- price-impact band width bounded `0 < width ≤ MAX_WIDTH` (`rd3-I-09`, `rd3-M-17`)

The general principle: **the module boundary currently converts write-time invariants into
read-time obligations, and then skips them.** Every interface documents its constraints in
prose and no call site enforces any of them:

| Interface claim | Call site that ignores it |
|---|---|
| `IPricing.sol:12` — "must be a valid nonzero price" | `PerpLogic.sol:1085` returns it raw into `valPnl`/`isHealthy` |
| `IFees.sol:9` — swap fees "≤ 1e6" | `PerpLogic.sol:693` destructures three `uint24`s, no sum check |
| `IFees.sol:23` — `liqFee` capped at 1e6 | `PerpLogic.sol:278`, `:493` use it uncapped |
| `IFunding.sol:14` — `|funding| ≤ 1e18` | `PerpLogic.sol:622` assigns the raw `int88` |
| `IPriceImpact.sol:11` — "sqrtMin ≤ sqrtMax" | `PerpLogic.sol:691` never checks; inverted bounds revert every swap, exit and liquidation |
| `IMarginRatios.sol:15` — `backstop < liq < init` | `PerpLogic.sol:116`, `:394` store without ordering checks |

Validating at write time costs nothing per trade. Validating at read time — the alternative
if the values stay behind a live call — costs gas on every trade forever.

### Tier 3 — lifecycle: the 13 findings nobody priced

The `seam-lifecycle` class is cheap, self-contained, and currently ignored: accrue-before-swap
in the six setters (`Perp.sol:232-262`), a nonzero timelock floor, expiry and `onlyOwner` on
queued actions, zero/codesize/interface checks on module addresses, and factory-side
validation of the assembled module set at market creation (`rd3-H-04`, the one lifecycle
High). This is where the pluggable architecture's real unpriced cost sits.

### Move the implementations back into `src/`

Highest value per unit of effort, and nearly free. `4bbe554` — the rollback target itself —
**renamed** `src/modules/*.sol` to `test/mocks/*.sol` (git records `similarity index 90%`;
the only edits were import paths and one `INT_WAD` → `WAD.toInt256()`). These were never test
doubles. But `script/Deploy.s.sol:11-15, 30-34` still deploys them, so the mark-price function
that decides liquidation eligibility sat outside the audited perimeter for all three rounds.
The audit filed this as Medium deploy hygiene (`rd3-M-01`) without drawing that conclusion.

### Liveness cost, which hardening does not remove

`openTaker` (`PerpLogic.sol:379-405`) makes **8 external staticcalls to 6 trusted contracts**.
Any one reverting bricks trading, exits, **and liquidations** — the mechanism behind
`rd3-L-08`, `rd3-I-09` and the *external dependency liveness dos* cluster. Keeping the modules
means keeping this, so the tier-1 try/catch-and-degrade pattern should extend to any module
whose failure would otherwise block a liquidation.

### Historical note on the "second implementation"

`origin/cgbm-beacon` carries both `src/modules/static/Fees.sol` and
`src/modules/upgradeable/Fees.sol` — the only case where two implementations of one interface
coexisted. Identical constants, identical curve; the sole delta is
`UUPSUpgradeable, Initializable, Ownable`. That was a **mutability** requirement, not a
polymorphism one. Worth knowing when deciding which modules genuinely need a swappable
address versus a governance-settable scalar.

### Current implementations, for reference

| Module | Implementation | LoC | Body |
|---|---|---|---|
| `IPricing` | `test/mocks/Pricing.sol` | 22 | one `pure` expression |
| `IFunding` | `test/mocks/Funding.sol` | 18 | one `pure` line |
| `IFees` | `test/mocks/Fees.sol` | 34 | five `constant`s |
| `IMarginRatios` | `test/mocks/MarginRatios.sol` | 30 | six `constant`s |
| `IPriceImpact` | `test/mocks/PriceImpact.sol` | 25 | two `constant`s, ignores 3 of 4 args |

These are thin today, which is the expected state for a design meant to be iterated on after
the audit — it is an argument for hardening the boundary before that iteration happens, not
for deleting the boundary.

### Honest risk of keeping them

Hardening does not remove the costs; it bounds them. You keep 8 external calls per trade and
the liveness coupling that comes with them, so the degrade-gracefully behavior has to be real
rather than assumed — a module reverting must never block a liquidation.

You also keep a permanent obligation to enforce module invariants at the boundary. That is
genuine ongoing work, and it is the price of the audit-isolation property. Before committing,
enumerate which knobs markets are actually expected to differ on. If the answer is fee levels,
margin ratios, price-impact width and a funding clamp, most of those want to be
governance-settable scalars behind a validated setter rather than swappable addresses — keep
the pluggable seam for the pieces with real logic (`IPricing`, `IPriceImpact`, the beacon) and
let the rest be bounded configuration.

---

## 2. `ModuleRegistry` — ENFORCE OR DELETE, not advisory

22 lines (`src/ModuleRegistry.sol:11-21`): a nested mapping and a `registerModule` that only
ever writes `true`. Its own header comment concedes the point — "It is informational only:
perps may still be created with modules that are not registered here."

**Approval is never checked anywhere.** Grepping `src/` returns only its own definition and
interface; the only consumers are test files and `script/Deploy.s.sol`.
`PerpFactory.createPerp` (`:43-99`) forwards `Modules memory modules` verbatim into
`new Perp(...)` with no registry lookup, no zero check, no codesize check.

**Advisory approval is the worst of the three options**, because it implies a safety property
to reviewers that nothing enforces. Either branch closes `rd2-M-04`, `rd1-L-06` and the
registry half of `rd3-M-01`; leaving it as-is closes none of them.

**Enforce it** if the plan is to audit and admit modules over time — which is the stated
intent, so this is probably the right branch. `PerpFactory.createPerp` and every module setter
must consult `isApproved`, and the registry needs a revoke path plus explicit semantics for
what revocation does to live markets already using that module (almost certainly: block new
markets and new installs, never retroactively brick an existing one). Budget for the
migration story; this is real work, not a one-line check.

**Delete it** (~22 LoC) if module changes will always go through the timelock under your own
control. The timelock plus tier-1/tier-2 validation already bounds what an installed module
can do, and that is the property that matters. A registry adds provenance, not safety.

The deciding question is whether third parties will ever author modules for markets you do
not control. If yes, enforce; if no, the registry is ceremony and the timelock is the real
control.

---

## 3. Timelocked admin — KEEP the concept, REPLACE the implementation

A timelock on risk-critical config is necessary. **This** timelock is unsafe, homegrown, and
~35 lines carrying four distinct defects:

- **Never initialized.** `timelock` is declared at `src/Perp.sol:77` and assigned only inside
  `setTimelock` (`:226`) — never in the constructor (`:81-110`). It is `0`, so `submit()` at
  `:198` sets `executableAt[data] = block.timestamp` and `_consumeTimelock()` at `:211`
  passes immediately. **The owner can submit and execute a beacon or pricing swap in the same
  transaction** (`rd1-L-05`, dup `rd3-L-06`).
- **Execution is permissionless.** None of the seven setters (`setTimelock`, `setBeacon`,
  `setPricingModule`, `setFundingModule`, `setFeesModule`, `setMarginRatiosModule`,
  `setPriceImpactModule`, `:224-262`) carry `onlyOwner` — they gate on `_consumeTimelock()`
  alone. Combined with no expiry, any third party can fire a matured action at a moment of
  their choosing (`rd3-L-09`).
- **Queue unbound to owner.** `mapping(bytes => uint256) executableAt` keyed on raw
  `msg.data`, never cleared on ownership transfer (`rd2-I-05`).
- **No accrual before the swap.** No setter calls `PerpLogic.touch`, so new module parameters
  apply retroactively over the un-accrued interval (`rd1-M-05`).

**Recommendation:** delete `submit`/`revoke`/`_consumeTimelock`/`abdicate`/`executableAt`
(~40 LoC) and make the Perp owner an off-the-shelf `TimelockController` with a nonzero
minimum delay. You inherit expiry, proposer/executor separation, cancellation and an audited
implementation, and `rd1-L-05`, `rd3-L-09`, `rd2-I-05` vanish as a class. Surviving settable
scalars then get plain `onlyOwner` setters with hard-coded range checks — range-checking a
`uint24` is trivial in a way that "validate an arbitrary contract implements `IFees` safely"
never is.

---

## 4. ERC721 positions — KEEP (hypothesis not supported)

The removal case does not hold. ERC721-ness is a thin, well-contained shell: four
authorization/mint/burn call sites in `Perp.sol` plus metadata. Removing it deletes ~50 net
lines out of ~1,500 in `Perp.sol` + `PerpLogic.sol` (~3%) and eliminates 4 Info/Low findings
— while churning the exact liquidation and backstop paths that already carry 25 findings.
That is a bad trade.

`PerpLogic` never calls `ownerOf`; ownership appears only as a destination address. There is
no `_beforeTokenTransfer` override, so transfers do not touch market state.

**What it buys:** transferability is genuinely required by the mechanism — `backstopMaker`
and `backstopTaker` (`Perp.sol:313`, `:340`) hand a position to a third party who tops up
margin. But that needs *ownership reassignment*, not ERC721. Composability is currently
illusory: no periphery contract or router exists in-repo, no test calls `transferFrom` or
`approve`, and positions are structurally hostile to NFT-Fi because any third party can seize
one permissionlessly via backstop. The real purchase is the retail product surface —
positions visible in wallets and explorers — which is a product decision, not an engineering
one.

**What it costs** is documented as NF-01 and NF-02 in `new-findings.md`: approval silently
grants the right to drain a position's margin (High, missed by the audit), sitting on top of
four unreconciled notions of whose money a position holds.

**Do these four targeted fixes instead:**
1. Route withdrawals to the position owner, not `msg.sender` (`PerpLogic.sol:182, 227, 435,
   453`) — matches the liquidation convention at `:322`, `:515`. Highest value, ~4 lines.
2. Skip the transfer when `positionRecipient == ownerOf(posId)` (`Perp.sol:313`, `:340`) —
   closes `rd3-I-03`.
3. Revert `tokenURI` for nonexistent ids (`Perp.sol:174-176`) — closes `rd3-L-01`.
4. Add the missing `_exists(posId)` in `backstopMaker` (`Perp.sol:310`) — NF-04.

Move ownership into `PerpStorage` and delete the `bool burn` plumbing only if you are
already refactoring `PerpLogic` for other reasons. Do not tie it to a decision about NFTs.

---

## 5. V4 substrate — KEEP; the zero findings were a coverage hole that it survives

The audit reviewed none of this: there is no `test/unit/perp-guard-hook/` directory, no test
exercises the guard's revert path, and no invariant in `test/invariant/PerpInvariant.t.sol`
asserts the accounting-token custody identity. The subsystem nonetheless holds up, because
its safety comes from construction rather than from checks.

**`AccountingToken` custody is structurally guaranteed, not merely asserted.**
`_beforeTokenTransfer` (`:70-72`) requires `from == address(0)`, and every Solady mutation
path routes through it. So `POOL_MANAGER.take()` always reverts, `settle()` can never credit
anyone, and `initialize` is one-shot — making PoolManager's balance ≡ `totalSupply` ≡
`type(uint120).max` permanently. That closes the path where someone could `sync; settle` a
free positive delta and mint claims. The `uint120` width is load-bearing and correct:
`type(uint120).max ≈ 1.33e36` sits under `int128.max ≈ 1.70e38`, so `PoolManager.mint`'s
`toInt128()` cast cannot revert; `uint128.max` would have.

**Two accounting tokens is load-bearing, not incidental.** A V4 `PoolKey` requires two
distinct currencies, so one is structurally impossible. Pairing against real USDC would put
real value in the AMM, converting a virtual pricing engine into a real one — the whole model
depends on the pool being a valueless price oracle while collateral sits as USDC in the
`Perp`. And a shared singleton across markets would put every market's claim reserve in one
pot, letting one market brick another. Per-market clone pairs give each its own isolated
reserve.

**`unlockCallback` settlement is balanced on every branch** (`Perp.sol:353-380`). The
`mint`/`burn` at `:373-377` is exhaustive over the sign of each currency delta and uses the
exact delta value — no truncation, no rounding — so both deltas are precisely zero at exit.
No branch takes claims without settling, and dust cannot exist because the settle amount *is*
the delta. Rounding is in the solvency-preserving direction: `lpFeeAmt` rounds up
(`PerpLogic.sol:696`) while V4's fee-growth conversion floors, so makers collectively reclaim
strictly less than was burned.

**Actions:** add the constructor flag assertion to `PerpGuardHook` (NF-05), lock the
`AccountingToken` implementation (NF-06), guard the unconditional donate unlock (NF-07), and
assert `feeDelta.amount0() == 0` where it is currently discarded silently
(`PerpLogic.sol:666-667`). Then write the tests that should have existed.
