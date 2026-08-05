# Feature-Necessity Audit

Assessment of the pre-audit baseline's feature surface: what the mechanism actually
requires, what each feature costs in findings and coupling, and a keep/simplify/remove
recommendation. Findings attribution is from `taxonomy.md`; all code claims are verified
against the `4bbe554` tree.

## Summary

| Feature | Findings drawn | Verdict |
|---|---|---|
| Pluggable modules (5 interfaces) | 12 (cluster) + 7 (attributed) | **Remove** — collapse to immutables and timelocked scalars |
| `ModuleRegistry` | 3 | **Remove** — zero on-chain consumers |
| Homegrown timelock | 5 | **Replace** with `TimelockController` |
| ERC721 positions | 5 (all Low/Info) | **Keep** — fix authorization semantics instead |
| Per-market metadata / `tokenURI` | 4 | **Keep**, validate at the setter |
| `PerpGuardHook` | 0 (unreviewed) | **Keep** + assert its own permission bits |
| `AccountingToken` (two clones) | 0 (unreviewed) | **Keep** — design is structurally sound |
| `unlockCallback` settlement | 1 (informational) | **Keep** — every branch verified balanced |

The single largest simplification available is **collapsing the module indirection**. The
NFT hypothesis does not survive contact with the code.

---

## 1. Pluggable modules — REMOVE

**The abstraction has never had a second implementation.** There is exactly one
implementation of every module type at the audited commit, and **all five live in
`test/mocks/`**:

| Module | Implementation | LoC | Body |
|---|---|---|---|
| `IPricing` | `test/mocks/Pricing.sol` | 22 | one `pure` expression |
| `IFunding` | `test/mocks/Funding.sol` | 18 | one `pure` line |
| `IFees` | `test/mocks/Fees.sol` | 34 | five `constant`s |
| `IMarginRatios` | `test/mocks/MarginRatios.sol` | 30 | six `constant`s |
| `IPriceImpact` | `test/mocks/PriceImpact.sol` | 25 | two `constant`s, ignores 3 of 4 args |

`script/Deploy.s.sol:11-15, 30-34` imports these from `../test/mocks/` and deploys them as
production (`rd3-M-01`).

The strongest evidence that the seam is unearned comes from the repo's own history. The
`origin/cgbm-beacon` branch carries both `src/modules/static/Fees.sol` and
`src/modules/upgradeable/Fees.sol` — the only case where two implementations of one
interface ever coexisted. They have identical constants and an identical curve; the only
delta is `UUPSUpgradeable, Initializable, Ownable`. That is a **mutability** requirement,
not a polymorphism requirement, and mutability is far cheaper as a governance-settable
scalar than as a swappable contract.

### The architectural cost: write-time invariants become read-time obligations

Every module interface documents constraints in prose, and **not one is checked at the call
site**:

| Interface claim | Call site that ignores it |
|---|---|
| `IPricing.sol:12` — "must be a valid nonzero price" | `PerpLogic.sol:1085` returns it raw into `valPnl`/`isHealthy` |
| `IFees.sol:9` — swap fees "≤ 1e6" | `PerpLogic.sol:693` destructures three `uint24`s, no sum check |
| `IFees.sol:23` — `liqFee` capped at 1e6 | `PerpLogic.sol:278`, `:493` use it uncapped |
| `IFunding.sol:14` — `|funding| ≤ 1e18` | `PerpLogic.sol:622` assigns the raw `int88` |
| `IPriceImpact.sol:11` — "sqrtMin ≤ sqrtMax" | `PerpLogic.sol:691` never checks; inverted bounds revert every swap, exit and liquidation |
| `IMarginRatios.sol:15` — `backstop < liq < init` | `PerpLogic.sol:116`, `:394` store without ordering checks |

This is the cleanest argument for collapse. Adding six validation blocks costs gas on every
trade forever and is the tax you pay *for having the boundary at all*. If the values are
constructor immutables or timelocked scalars, you validate once at write time and never
again at read time.

**Liveness cost:** `openTaker` (`PerpLogic.sol:379-405`) makes **8 external staticcalls to 6
distinct trusted contracts**. Any one of them reverting bricks trading, exits, **and
liquidations** — the mechanism behind `rd3-L-08`, `rd3-I-09` and the *external dependency
liveness dos* cluster.

### Per-module disposition

- **`IMarginRatios` → remove.** Six constants, no inputs. Constructor-set immutable struct
  validated once (`0 < backstop < liq < init ≤ 1e6`). Kills `rd3-I-14` structurally.
- **`IFees` → remove as a contract, keep as parameters.** Three immutable swap-fee scalars,
  one immutable `liqFee`, one inlined kinked utilization curve. Kills `rd3-I-04`.
- **`IFunding` → inline.** Single call site (`PerpLogic.sol:622`); the implementation is one
  line. Inline with a governance-settable clamp on `|rate|`.
- **`IPricing` → inline. This is the important one.** See NF-03 in `new-findings.md`: the
  mark price that decides liquidation eligibility currently lives in `test/`, outside the
  audited perimeter, and puts 50% weight on the manipulable live spot — the mechanism behind
  the critical `rd3-C-02`. Inlining forces it into scope.
- **`IPriceImpact` → simplify, don't remove the mechanism.** This is the only module with a
  real argument for varying behavior, and it is the manipulation-resistance backstop on a
  manipulable V4 spot. Inline the band with a governance-settable width bounded at the
  setter. Kills `rd3-I-09`.

**Keep `modules.beacon` as a first-class, timelocked, validated dependency.** It is a
genuinely external oracle with a real multi-implementation story. Do not fold it into this
collapse.

### Honest risk

You lose per-market module customization at creation time, and the ability to de-risk a
live market by swapping in stricter margin ratios mid-volatility. **Mitigation:** keep
margin ratios as timelocked *scalars* with setter-enforced bounds rather than fully
immutable — this preserves the operational capability while eliminating "arbitrary code
decides who gets liquidated." Before committing, enumerate exactly which knobs markets are
expected to differ on; if the answer is fee levels, margin ratios, price-impact width and
funding clamp, constructor scalars cover it. If it includes a different *functional form*
of the funding curve, use a versioned factory — which is the better answer regardless,
since it makes market behavior immutable per market.

Also measure `forge build --sizes` before committing: `PerpLogic.sol` is 1117 lines and
inlining adds ~150.

---

## 2. `ModuleRegistry` — REMOVE

22 lines (`src/ModuleRegistry.sol:11-21`): a nested mapping and a `registerModule` that only
ever writes `true`. Its own header comment concedes the point — "It is informational only:
perps may still be created with modules that are not registered here."

**Approval is never checked anywhere.** Grepping `src/` returns only its own definition and
interface; the only consumers are test files and `script/Deploy.s.sol`.
`PerpFactory.createPerp` (`:43-99`) forwards `Modules memory modules` verbatim into
`new Perp(...)` with no registry lookup, no zero check, no codesize check.

The taxonomy's cluster metadata proposes the *opposite* fix — make the registry enforced,
add a revoke path, check it in six setters. That is the expensive branch: it makes the
registry load-bearing and requires revoke-doesn't-brick-live-markets semantics and a
migration story. **Deleting it closes the same findings** (`rd2-M-04`, `rd1-L-06`, the
registry half of `rd3-M-01`) for ~22 LoC removed. Take the deletion unless there is a
concrete third-party-module business line — and if there is, the registry as written does
not deliver it.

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
