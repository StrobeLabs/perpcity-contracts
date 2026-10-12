# perpcity-contracts

Perpetual futures markets on Arbitrum. Each `Perp` owns one market, with a dedicated Uniswap V4 pool
and an external beacon for the index.

Keep this file focused on durable engineering guidance. Ordinary feature changes do not require updates
here. Update it when repository workflows or architecture conventions change, or when explicitly asked.
Read current source, configuration, and tests for function behavior, roles, parameters, and limits.

## Commands and checks

Foundry configuration in `foundry.toml` is authoritative. Keep Solidity pragmas pinned to its compiler
version, never `^`. Compiler and optimizer settings are deliberate because deployable code is close to
size limits; do not change them casually.

```sh
just                                                    # install Foundry and dependencies
forge build
forge test --no-match-contract '(Fuzz|Invariant)Test$'    # unit
forge test --match-contract '(Fuzz|Invariant)Test$'       # fuzz and Foundry invariant
FOUNDRY_PROFILE=deep forge test                         # deep fuzz budget (ci-deep.yml)
just invariant                                          # local Echidna
just invariant-ci                                       # CI Echidna
just invariant-deep                                     # deep Echidna (ci-deep.yml)
just benchmark                                          # generate gas tables
just benchmark-compare                                  # compare gas with existing tables
forge fmt --check
forge build --sizes --skip 'test/**' --skip 'script/**'
just check-storage-layout                               # before upgrading markets: Perp layout vs snapshot
just storage-layout-snapshot                            # after deploying an implementation: refresh snapshot
```

Run formatting and the affected test partition before committing code. Run the size check after changes
that affect deployable code. Pull requests and pushes run `ci.yml` with the default profile and
`just invariant-ci`. `ci-deep.yml` calls the same workflow on main (Mon/Wed/Fri, or manually) with the `deep`
profile and `just invariant-deep`.

Keep required workflow jobs, including aggregate jobs, unconditional. Coordinate check-name changes with
the branch ruleset; skipped required checks can count as passing. Invariants run under Echidna, separately
from Foundry tests. Shared job setup lives in `.github/actions/setup`. Read `.github/workflows/` for the
current jobs.

## Source navigation

- `src/Perp.sol`: market storage, entry points, ownership, administration, V4 callback, and the UUPS
  initializer and upgrade authorization.
- `src/libraries/`: business logic, shared storage types, constants, and errors.
- `src/modules/` and `src/interfaces/`: market configuration and external interfaces.
- `test/UnitBase.sol`, `test/Base.sol`, and `test/invariant/Setup.sol`: separate test fixtures.
- `test/invariant/README.md`: required Echidna runtime and harness setup.
- `script/Deploy.s.sol` and `justfile`: deployment and tooling. `script/DeployPerpProxy.s.sol`,
  `script/UpgradePerpProxy.s.sol`, and `script/SetPerpImplementation.s.sol` create, upgrade, and repoint
  markets; `script/check-storage-layout.js` is the layout check the upgrade script runs.
- `benchmark/`: gas scenarios and generated results. `halmos/` is legacy; ignore it.

For accounting, funding, capacity, liquidation, and withdrawal-controller work, load
`.claude/skills/perp-mechanics/SKILL.md` and follow its source references.
For security reviews and reported findings, read `TRUST_ASSUMPTIONS.md` first. Respect its intended
behaviors and configuration assumptions.

## Architecture and conventions

- Keep business logic in stateless libraries operating on `PerpStorage storage`. `Perp` owns storage and
  entry-point plumbing. Respect contract size constraints when choosing a library.
- `Perp` is a UUPS implementation deployed once; `PerpFactory` creates each market as an ERC-1967 proxy and
  initializes it atomically, so per-market identity is proxy storage. The layout is append-only: `_s` is declared
  last so new fields go at the end of `PerpStorage`; never reorder or retype existing fields. The owner upgrades
  immediately; the governor can abdicate upgrades.
  `script/storage-layout/Perp.json` is the deployed layout: snapshot it after deploying an implementation and
  run `just check-storage-layout` before upgrading markets (the upgrade script does). It is not a CI check.
- Pass context such as the pool id into delegatecalled libraries explicitly; they cannot read the caller's
  immutables.
- Positions are records, not NFTs. Keep IDs monotonic and route ownership changes through
  `_updatePositionOwner` so ownership events remain consistent.
- Modules are trusted market configuration. Follow `TRUST_ASSUMPTIONS.md` when deciding which validation
  belongs on-chain.
- User collateral is USDC tracked in market storage. Accounting tokens and V4 claims are internal plumbing.
  Trace accounting and withdrawal-controller effects in source when changing USDC flows.
- Use `// SPDX-License-Identifier: GPL-3.0-or-later` and an exact Solidity pragma on every Solidity file.
- Add NatSpec to public/external functions. Keep comments concise; audit finding codes belong in PRs or
  commits, not source comments.
- In `src/`, group imports as `@`-scoped packages then `solady`, a blank line, then local interfaces,
  libraries, and contracts, each sorted by path. The formatter does not sort imports here.
- Keep addresses in `src/libraries/Constants.sol` or deployment configuration. Read shared units and sign
  conventions from the `src/libraries/Structs.sol` header rather than duplicating them.

## Testing

- Name fuzz contracts `*FuzzTest` and Foundry invariant contracts `*InvariantTest` to put them in the fuzz
  partition and exclude them from the unit run.
- Unit tests use `Base` from `test/UnitBase.sol`; fuzz tests use a different `Base` from `test/Base.sol`.
  Check fixture imports and helpers before reusing them. Invariants use their own setup and `hevm`.
- Inspect fixtures and `lib/beacons/src/` for beacon binding and timestamp behavior. Stock Homebrew Echidna
  cannot run this harness; use the setup documented in `test/invariant/README.md`.
- Fuzz and invariant budgets come from `foundry.toml` profiles (`default` locally and on PRs, `deep` in
  `ci-deep.yml`); do not add per-test `/// forge-config` overrides.
- Bug fixes need a regression test that fails when the bug is reintroduced. Temporarily revert the fix to
  verify this. Use small storage harnesses for internal library logic and assert event payloads where relevant.
- Benchmark scenarios must assert the conditions their labels claim. Keep generated tables tied to the
  measured revision. Repo-wide formatting skips `benchmark/`; run `forge fmt benchmark/` after editing it.

## Dependencies and deployment

- Dependencies are git submodules. `lib/beacons` is private; CI needs `BEACONS_SUBMODULE_SSH_KEY`.
  Verify dependency APIs against the checked-out source.
- Read `.env.example`, `justfile`, and `script/Deploy.s.sol` for current chains, environment variables, and
  deployment commands.
- Deployment generates `cache/deploy-config/ExternalAddresses.sol` and remaps `deploy-config/` to it.
  `src/config/ExternalAddresses.sol` contains local/test defaults, not deployment records. Do not hand-edit
  either address file; use the deployment configuration flow.
- Deployment relies on CREATE2 hook permissions and predicted factory addresses. The Perp implementation is
  deployed before the factory address is predicted. Preserve deployment order and address assertions unless
  deliberately updating the deployment design.
