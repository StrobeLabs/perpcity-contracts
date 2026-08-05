# Defects found during the architecture review (not in the Guardian boards)

These were surfaced while assessing feature necessity against the pre-audit baseline
`4bbe554`. They are not in any of the three audit rounds. Each was verified against the
working tree at the cited lines.

---

## NF-01 — ERC721 approval silently grants the right to drain a position's margin

**Severity:** High
**Scope:** core-mechanism
**Cluster:** margin custody / authorization
**Status:** verified against baseline

`Perp.adjustMaker` (`src/Perp.sol:297`) and `Perp.adjustTaker` (`src/Perp.sol:323`) gate on
`_isApprovedOrOwner(msg.sender, params.posId)`. In solady, that predicate is satisfied by
three distinct principals, not one (`lib/solady/src/tokens/ERC721.sol:636-641`): the owner,
any operator set via `setApprovalForAll`, and the per-token address set via `approve`.

`PerpLogic` then pays withdrawals to `msg.sender`, not to the position owner:

```
src/libraries/PerpLogic.sol:182   transferMargin(s, p.marginDelta, msg.sender);            // maker withdraw
src/libraries/PerpLogic.sol:227   transferMargin(s, -(pos.margin... ), msg.sender);        // maker full close
src/libraries/PerpLogic.sol:435   transferMargin(s, p.marginDelta, msg.sender);            // taker withdraw
src/libraries/PerpLogic.sol:453   closeTaker(s, msg.sender, p.posId, equity.toUint256());  // taker full close
```

The liquidation paths do the opposite and pay the owner (`PerpLogic.sol:322`, `:515`), so
the codebase already contains both conventions.

**Failure scenario.** A user lists a position NFT on any marketplace, which requires
granting the marketplace conduit either `approve(conduit, posId)` or
`setApprovalForAll(conduit, true)`. That conduit — or anyone able to induce a call through
it — can now call `adjustTaker` with a negative `marginDelta` and receive the USDC at its
own address. The position is never transferred and no sale occurs. The single capability
that ERC721 positions are meant to enable (selling a position) is the capability that is
unsafe to grant.

**Fix.** Route withdrawals to the position owner rather than the caller at all four sites,
matching the liquidation convention. Roughly four lines, and it also collapses the
two-sources-of-truth problem below.

---

## NF-02 — Four different notions of "whose money this is"

**Severity:** Medium (architectural)
**Scope:** core-mechanism
**Cluster:** margin custody and solvency accounting
**Status:** verified against baseline

The protocol never settles on a single owner-of-funds concept:

| Concept | Where | Used for |
|---|---|---|
| `params.holder` | `src/Perp.sol:292`, `:318` | mint destination at open |
| `msg.sender` | `PerpLogic.sol:182/227/435/453`, and deposits at `:1107` | adjust payouts and all deposits |
| `ownerOf(posId)` | `PerpLogic.sol:322`, `:515` | liquidation payouts |
| `positionRecipient` | `src/Perp.sol:313`, `:340` | backstop seizure destination |

Nothing reconciles these. NF-01 is the exploitable consequence, but the divergence is the
root cause and should be fixed as one decision rather than four patches.

---

## NF-03 — The mark-price function was never in audit scope

**Severity:** observation about audit coverage, not a new defect
**Related existing findings:** `rd3-M-01` (Medium, "Deploy Script Still Uses Mock Contracts"), `rd3-C-02`
**Status:** verified against baseline

`markPrice()` (`src/libraries/PerpLogic.sol:1085`) delegates to the pricing module, and its
result drives unrealized PnL, position value, and **liquidation eligibility** — consumed at
`PerpLogic.sol:362, 400, 441, 491, 540, 581`. The only implementation of `IPricing` in the
repository is `test/mocks/Pricing.sol`, and `script/Deploy.s.sol:11-15, 30-34` imports it
from `../test/mocks/` and deploys it as production.

The formula (`test/mocks/Pricing.sol:18-20`) is:

```solidity
uint256 adjustedIndex = index + emaAmmPrice;
uint256 delta = adjustedIndex > emaIndex ? adjustedIndex - emaIndex : 0;
return FixedPointMathLib.avg(ammPrice, delta);
```

which reduces to `avg(ammPrice, index + (emaAmmPrice - emaIndex))` — the average of the
**live** AMM spot and an index adjusted by the EMA premium. It is dimensionally coherent,
but it places **50% weight on the instantaneously manipulable spot price**, which is
precisely the mechanism behind the critical `rd3-C-02` (same-block mark manipulation
enables profitable atomic self-liquidation).

The audit filed the deploy-script issue as Medium hygiene. The sharper point it did not
draw out: because this function lives under `test/`, the most safety-critical formula in
the protocol sat outside the audited perimeter across all three rounds. Whatever else is
decided about pluggable modules, the mark-price computation must be moved inside `src/`
and into scope.

---

## NF-04 — `backstopMaker` is missing the `_exists` gate its siblings have

**Severity:** Low
**Scope:** periphery
**Status:** verified against baseline

`src/Perp.sol:310` (`backstopMaker`) has no `_exists(posId)` check, while the comparable
paths at `:304`, `:330` and `:337` all have one. An asymmetry of this kind is worth closing
on principle even where no exploit is currently reachable through it.

---

## NF-05 — `PerpGuardHook` never asserts its own permission bits

**Severity:** Medium (deployment-class)
**Scope:** periphery
**Status:** verified against baseline

`src/PerpGuardHook.sol:23-25` is the entire constructor:

```solidity
constructor(address factory) {
    PERP_FACTORY = factory;
}
```

The four V4 permission flags the contract's whole security model rests on
(`beforeAddLiquidity`, `beforeRemoveLiquidity`, `beforeSwap`, `beforeDonate` =
`REQUIRED_HOOK_FLAGS 0x0AA0`) are enforced **only** by an off-chain address-mining loop in
`script/Deploy.s.sol:75-82`. V4's own `Hooks.isValidHookAddress` checks delta-flag
consistency and non-zero address only — it never verifies that a specific flag is set.
Canonical V4 hooks call `Hooks.validateHookPermissions(this, getHookPermissions())` in the
constructor; this one does not.

**Failure scenario.** A redeploy to a new chain, by a deployer using their own script, a
different CREATE2 factory, or an edited `REQUIRED_HOOK_FLAGS`, yields an address with bit 11
(`BEFORE_ADD_LIQUIDITY`) clear but the rest set. `PERP_FACTORY()` still matches, the
`require`s at `Deploy.s.sol:52,55-56` still pass, the pool initializes, and every unit test
still passes — because tests hardcode `address(0x...0aa0)` (`test/UnitBase.sol:45`) and
**no test exercises the guard's revert path at all**. V4 simply never calls
`beforeAddLiquidity`. The guard is silently half-disabled with no on-chain signal.

**Fix.** One line in the constructor: `require(uint160(address(this)) & 0x3FFF == 0x0AA0)`.

**Coverage note.** There is no `test/unit/perp-guard-hook/` directory. The only references to
the hook in the suite are deployment lines (`test/Base.sol:104`, `test/UnitBase.sol:177`) and
four getter assertions (`test/unit/perp-factory/PerpFactory.t.sol:83-86`). Nothing asserts
`UnauthorizedPoolAction` is ever reachable.

---

## NF-06 — The `AccountingToken` implementation contract is permissionlessly initializable

**Severity:** Low (hygiene; not exploitable for value)
**Scope:** periphery
**Status:** verified against baseline

`src/AccountingToken.sol` has **no constructor**, so the implementation deployed at
`script/Deploy.s.sol:44` leaves `isInitialized == false`. Anyone can deploy a contract that
calls `POOL_MANAGER.unlock(...)` and, from inside the callback, call
`AccountingToken(impl).initialize(attacker)` — minting `uint120.max` ERC-20 to the
PoolManager and `uint120.max` ERC-6909 claims to an address of their choosing.

**Why the impact is genuinely low, stated precisely:** clones get fresh storage, so no live
market is affected; and the minted claims are unusable because `_beforeTokenTransfer`
(`AccountingToken.sol:70-72`) requires `from == address(0)`, so any `take` of that currency
reverts. This is free creation of a worthless token, not theft. It is still a live unowned
mint on a production contract that three audit rounds did not flag.

**Fix.** `constructor() { isInitialized = true; }` — the flag lands on the implementation
only; clones still start `false`.

---

## NF-07 — Unconditional second `unlock` round-trip on every swap

**Severity:** Low (gas + a narrow liveness edge)
**Scope:** core-mechanism
**Status:** verified against baseline

`src/libraries/PerpLogic.sol:696-697` fires a full second `unlock`/callback round-trip on
every swap, unconditionally — including when `lpFee == 0` and `sr.lpFeeAmt == 0`, where it
donates nothing. That is ~30-40k wasted gas per taker trade in any zero-LP-fee market.

It also opens a narrow liveness edge: V4's `Pool.donate` reverts `NoLiquidityToReceiveFees`
whenever `state.liquidity == 0`, even for a `(0, 0)` donation. A swap that exactly exhausts
the last in-range position succeeds at `:678` and passes the fill check at `:681`, then
reverts at `:697` and unwinds the whole trade. It fails safe, but it is unnecessary surface.

**Fix.** Guard with `if (sr.lpFeeAmt != 0)`. Note this is **not** a fix for `rd1-H-04` (LP
fees accruing to final-tick liquidity), which needs the donate restructured into the swap
path and is a separate decision.

---

## Not a defect, but worth an assertion

`src/libraries/PerpLogic.sol:666-667` silently discards `feeDelta.amount0()`. That is correct
today only because two independent facts hold: the pool `fee` is hardcoded `0`
(`PerpFactory.sol:67`), and `Perp.sol:367` hardcodes `amount0 = 0` on donate — so
`feeGrowthGlobal0X128` is provably always zero. This is also the one place where
`PerpGuardHook.beforeDonate` is genuinely load-bearing: it is what prevents a third party
from ever donating `currency0`. If a dynamic fee or a `currency0` donate is introduced later,
perp-side LP fees would be silently absorbed into the Perp's claim balance and never
attributed to any maker. Add `assert(feeDelta.amount0() == 0)` or an explicit comment.
