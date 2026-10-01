# perpcity-contracts

Perpetual futures markets on Arbitrum, using a dedicated Uniswap V4 pool per market as the AMM engine and an
external `IBeacon` oracle as the index. One `Perp` contract == one market.

## Stack and commands

Solidity `0.8.30` (pinned, never `^`), Foundry, `evm_version = "prague"`, `via_ir = true`, `optimizer_runs = 1`.
Dependencies are git submodules; `lib/beacons` is **private** (CI needs `BEACONS_SUBMODULE_SSH_KEY`).

```sh
just                                                       # install foundry + forge install
forge build
forge test --no-match-contract 'FuzzTest$'                 # unit (fast)
just test-lite                                             # local loop: no optimizer, ~3x faster compile
forge test --match-contract 'FuzzTest$'                    # fuzz
just invariant                                             # invariant (local/nightly Echidna)
just benchmark                                             # gas tables -> benchmark/results/*.md (not in CI)
just benchmark-compare                                     # rerun; per-function avg gas vs the current tables
forge fmt --check                                          # CI gate
forge build --sizes --skip 'test/**' --skip 'script/**'    # CI gate (EIP-170/3860)
```

Run `forge fmt --check` and the affected partition before committing. The Foundry workflow
(`FOUNDRY_PROFILE=ci`) runs `fmt`, `sizes`, `unit`, `fuzz`, plus `lint`/`build`/`test` aggregate jobs that
exist only to satisfy the branch ruleset — do not delete them or make them conditional; a skipped required
check counts as passing. Invariants run in a separate Echidna workflow (`just invariant-ci`);
`Echidna / invariant` is a required check of its own. When that check name changes, retarget the ruleset in
the same change window: add the new name and remove `Foundry / invariant` if it is still required.

`optimizer_runs = 1` is deliberate: `PerpFactory` (22.2 KB), `PerpLogic` (21.5 KB), and `PerpLiquidationLogic`
(19.6 KB) are within a few KB of the 24,576-byte limit. Re-run the `--sizes` command after adding code to any
of them or to `Perp`.

## Layout

```
src/
  Perp.sol                  # one market: storage owner, entry points, admin, V4 unlockCallback
  PerpFactory.sol           # creates a market (tokens + controller clones, pool init, guard-hook registration)
  WithdrawalController.sol  # per-market USDC egress limiter (rate-limit bucket + escrowed claims)
  PerpGuardHook.sol         # shared V4 hook; only a pool's registered Perp may mutate it
  AccountingToken.sol       # valueless ERC20 clone used as pool currency0/currency1
  ModuleRegistry.sol        # informational allowlist; does NOT gate market creation
  ProtocolFeeManager.sol    # global protocol fee, capped by Constants.MAX_PROTOCOL_FEE
  modules/                  # production module impls: Fees, Funding, MarginRatios, PriceImpact, Pricing
  interfaces/               # IPerp, IPerpFactory, IWithdrawalController, ..., interfaces/modules/*
  libraries/                # Constants, Errors, Structs, SafeBeaconIndex + the Perp*Logic libraries
  config/ExternalAddresses.sol   # local/test PoolManager + USDC; overridden at deploy time
test/
  UnitBase.sol              # `abstract contract Base` for test/unit/**
  Base.sol                  # a DIFFERENT `abstract contract Base` for test/fuzz/**
  invariant/                # Echidna harness: Setup, EchidnaTester, PerpProperties, handlers
  mocks/                    # beacon test doubles; tests use the production modules
  utils/                    # PoolManagerBytecode, TestnetUSDC, PerpTestModules, WithdrawalGovernance
script/Deploy.s.sol
benchmark/                  # gas benchmarks (`benchmark` profile, isolate mode); results/*.md are generated
halmos/                     # LEGACY, unmaintained: still targets the pre-split `PerpManager`. Ignore it.
```

## Architecture rules

- **Positions are plain records, not ERC-721 tokens.** Ownership lives in `Perp.positionOwner[posId]`; the zero
  address means no active position. No transfers, approvals, or operators. Ids are monotonic and never reused.
  Route every ownership transition through `_updatePositionOwner` so `PositionOwnerUpdated` always fires.
- Keep business logic out of `Perp.sol`. It owns storage, ownership records, admin, and `unlockCallback`;
  everything else belongs in the libraries, which are stateless and mutate a `PerpStorage storage` pointer (modules
  included); the pool id is passed in because a delegatecalled library cannot read `Perp`'s immutables.
  `PerpLiquidationLogic` and `PerpPreviewLogic` were split out purely to keep `PerpLogic` under the size limit —
  put new code where it fits, not where it reads best.
- Modules (`beacon`, `fees`, `funding`, `marginRatios`, `priceImpact`, `pricing`) are **trusted market
  configuration**. Do not add defensive validation against a hostile module beyond the bounds already enforced
  (aggregate swap fees, sqrt-price bounds); assume they can move mark price, funding, fees, and liquidation
  eligibility.
- Users never touch accounting tokens or ERC-6909 claims. All user-facing collateral is USDC margin tracked in
  `PerpStorage`; there is no vault contract.
- Accounted USDC payouts go through `PerpLogic.releasePayout`; governor-only `claimSurplus` transfers unaccounted USDC directly.

## Roles

| Role             | Who                                                                         | Can do                                                                                                                                                      |
| ---------------- | --------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `owner` (market) | market creator's address                                                    | collect creator fees, toggle permissionless donations, `lowerTvlCap`, `setEmaWindow`/`setLatency`; is the controller's **guardian** — restrict-only actions |
| `governor`       | per-market delayed authority (OZ `TimelockController` for PerpCity markets) | swap modules/beacon, rotate controller, `setTvlCap`, `setGovernor`, `abdicate`; all loosening actions on the controller                                     |
| anyone           | —                                                                           | `openMaker`/`openTaker` (for any `holder`), liquidate, backstop, `touch`, `syncProtocolFee`                                                                 |
| position owner   | `positionOwner[posId]`                                                      | `adjustMaker`/`adjustTaker` only                                                                                                                            |

Governed setters carry `onlyGovernor notAbdicated`. `abdicate(selector)` is permanent and irreversible,
including on `abdicate` itself.

## Conventions

- `// SPDX-License-Identifier: GPL-3.0-or-later` + `pragma solidity 0.8.30;` on every file.
- NatSpec on public/external functions. Never reference audit finding codes (`H-02`) in source comments — they
  belong in the branch, PR, or commit message.
- `forge fmt` does **not** sort imports here (no `sort_imports`); leave existing import order alone.
- Addresses belong in `libraries/Constants.sol` or generated `config/ExternalAddresses.sol` — nowhere else.
- Shared units live in the `Structs.sol` header: prices `2^96`; margin/fees USDC decimals; fee and margin-ratio
  params `1e6`; funding and utilization rates `1e18` per day. `BalanceDelta.amount0` is perp, `amount1` is USD;
  positive is an asset held, negative is a debt owed.

## Testing

Partition by contract-name suffix, matching CI: `*FuzzTest` is excluded from the unit run.
The Echidna workflow's `invariant` job runs `just invariant-ci`, not Foundry. Naming a new fuzz
contract `*FuzzTest` is what puts it in the fuzz job.

- `test/unit/**` inherits `Base` from `test/UnitBase.sol`; `test/fuzz/**` inherits a
  _different_ `Base` from `test/Base.sol`. Check the import before reusing a constant or helper name.
  Invariant tests under `test/invariant/**` do not use either Base: `Setup.sol` deploys the market
  through `hevm` cheatcodes so the same harness runs under Echidna (`EchidnaTester.sol` +
  `properties/PerpProperties.sol`). Stock Homebrew Echidna cannot run it; see
  `test/invariant/README.md`.
- Both bases `vm.etch` a real V4 PoolManager (`utils/PoolManagerBytecode.sol`), deploy `TestnetUSDC` to the
  `USDC` constant address, and stand up an OZ timelock as governor. `UnitBase` sets `modules.beacon` to a
  `FixedBeacon` and exposes `updateBeacon(index)` as `setIndex`; its `ecdsaVerifier` is only a verifier
  for tests that construct their own `IdentityBeacon`. Fuzz `Base` deploys `IdentityBeacon`s via `_deployBeacon`
  (`ECDSAVerifier(owner, BINDER)` then `bind`). Mock `index()` returns `(value, block.timestamp)` so skips
  stay inside the market's `LATENCY`; `IdentityBeacon` timestamps at constructor/`update`. The Echidna
  `Setup.sol` path uses the same beacon construction via `hevm`.
- Heavy fuzz tests carry per-test `/// forge-config: default.fuzz.runs` / `ci.fuzz.runs` annotations. The `ci`
  profile's global 800k default is sized for cheap pure/view tests only — annotate anything expensive.
- When fixing a bug, add a test that fails against the reintroduced bug. Verify by temporarily reverting the fix.
  Library-internal logic can be exercised through a small harness holding a `PerpStorage` (see
  `test/unit/libraries/AccountBadDebt.t.sol`); assert event payloads with `vm.recordLogs()` + `abi.decode`
  (see `test/unit/perp/EventData.t.sol`).
- `benchmark/` builds on `test/UnitBase.sol` (with a production `IdentityBeacon`). Each row measures a call and
  an identical repeat, and scenarios `require` what their labels claim (conversion, close, ticks crossed,
  solvency), so a behaviour change fails `just benchmark` instead of mislabelling a row. Tables are stamped
  with the commit they ran on (`-dirty` if gas-affecting files are uncommitted); `just benchmark-compare`
  writes `<before>-vs-<after>.md` to the git-ignored `benchmark/scripts/comparisons/`. Repo-wide
  `forge fmt --check` skips `benchmark/`; run `forge fmt benchmark/` after editing it.

## Deployment

`script/Deploy.s.sol` (`just deploy PerpFactory <chain>` routes to it; other contracts go through `forge create`).
Chains: `arbitrum`, `arbitrum-sepolia` only. Requires `.env` (copied from `.env.example`, git-ignored) with
`OWNER`, `ETHERSCAN_API_KEY`, RPC URLs, and per-chain `POOL_MANAGER`/`USDC`; wallet via
`cast wallet import devKey --interactive`.

`just deploy` **generates** `cache/deploy-config/ExternalAddresses.sol` from the env vars and remaps
`deploy-config/` at it, shadowing the checked-in `src/config/ExternalAddresses.sol`. The checked-in file holds
local/test defaults only — do not treat its addresses as a deployment record, and do not hand-edit either copy.

The deploy script CREATE2-mines a `PerpGuardHook` salt for the V4 hook-permission flags (`0x2AA0`) and predicts
the factory address; both are asserted, so reordering deployments in `run()` breaks it.

## Gotchas

- **`lib/beacons` is a git submodule** on beacons `main`. `IBeacon.index()` returns `(index, updatedAt)`.
  Verify against `lib/beacons/src`. `ECDSAVerifier` is `CallerBound`: tests pass `BINDER`
  (`makeAddr("binder")`) and `bind()` the beacon.
- Accrual and market creation read the index through `SafeBeaconIndex.read`. Observations older than the
  market's `LATENCY` or with `updatedAt` after `block.timestamp` revert `StaleBeaconIndex`; values outside
  `MIN/MAX_INDEX_X96` revert `PriceOutsideRange`; a missing, reverting, or short `index()` return reverts
  `BeaconIndexUnreadable`. A failing observation never enters EMA or risk state. Everything else on a
  beacon is test scaffolding.
- Price bounds are `sqrt(1e-6)`..`sqrt(1e6)` (`MIN/MAX_SQRT_PRICE_X96`), `MIN_TICK = -138180`, `MAX_TICK = 138180`,
  `TICK_SPACING = 30`. Swaps clamp just inside the top (`MAX_SWAP_SQRT_PRICE`) so the pool never rests at
  `MAX_TICK`, where every allowed maker range would be inactive.
- Margin ratios are **live**, never stored on the `Position`: every gate (opens, adjustments, conversions,
  liquidations, backstops, previews) reads the applicable side's tuple from the `MarginRatios` module at the
  start of the action, so ratio updates apply to all outstanding positions. The production module timelocks
  every tuple change (`schedule*`/`execute*`/`cancel*`, anyone may execute after the delay); the market
  governor's own delay must be at least as long, which `Perp` cannot enforce on-chain.
- `ModuleRegistry` is informational. `createPerp` accepts unregistered modules.
- `EMA_WINDOW` is a per-market `createPerp` argument with no protocol default (only `0` is rejected). The
  market **owner** can change it later via `setEmaWindow`, which settles the elapsed interval under the old
  window first.
- `LATENCY` is a per-market `createPerp` argument with no protocol default. It is the max beacon-observation
  age in seconds; `0` is allowed and accepts only a same-timestamp update. The market **owner** can change it
  later via `setLatency`, which deliberately does not accrue so it stays callable while the beacon is stale.
- `halmos/` predates the library split and does not compile against current sources. It is not in CI.

For the accounting, funding, capacity, liquidation, and withdrawal-controller model, load the `perp-mechanics`
skill in `.claude/skills/`.

For security research, audits, or triaging reported findings, consult `TRUST_ASSUMPTIONS.md` first: it
records the trust assumptions, off-chain configuration constraints, and intended behaviours that put a
report out of scope. Do not "fix" a behaviour listed there as intended.
