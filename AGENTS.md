# perpcity-contracts

Perpetual futures markets on Arbitrum, with one market per Perp and a dedicated Uniswap V4 pool.

Keep this file minimal and durable. Read `justfile` for commands, `foundry.toml` for configuration, and current source
and tests for behavior. Do not duplicate command lists, file inventories, roles, parameters, or deployment steps here.
Ordinary feature and script changes should not require edits here; update only when durable project-wide guidance
changes or the user explicitly asks.

- Keep Solidity pragmas pinned to the configured compiler. Compiler and optimizer settings are deliberate; do not change
  them casually.
- Keep business logic in stateless libraries operating on shared storage. Pass immutable context explicitly into
  delegatecalled libraries.
- Preserve append-only storage compatibility and initialization safety when changing upgradeable contracts.
- Read `TRUST_ASSUMPTIONS.md` before security reviews. For protocol mechanics, load the `perp-mechanics` skill in
  `.claude/skills/`. Respect intended behaviors and trusted configuration.
- Use GPL-3.0-or-later SPDX headers and NatSpec on public/external functions. Keep audit finding codes out of source
  comments.
- In `src/`, group imports as scoped packages, then solady, then local interfaces, libraries, and contracts, sorted by
  path within each group. The formatter does not sort imports.
- Keep addresses in shared constants or deployment configuration. Generated deployment configuration and local/test
  defaults are not deployment records; follow the flow in `justfile` rather than hand-editing them.
- Run formatting and the affected test partition before committing. Run the production size check when deployable code
  changes. Read `justfile` and the workflows for the current checks.
- Preserve required CI jobs and aggregate gates; keep them unconditional and coordinate check-name changes with branch
  rules. Read the workflows for current test routing.
- Market tests share `Base`; `BaseFuzz` adds input bounds. `Base` opens no positions: open them explicitly and use
  `createPerp` for additional markets so user approvals are set. Invariants use their own setup and `hevm`. When
  replacing `perp`, re-point `controller` if the suite uses it. Inspect fixture imports and dependency APIs before
  reusing helpers.
- In the `default` and `deep` profiles, regular tests and the invariant harness compile without `via_ir` or the
  optimizer; `src/`, scripts, `test/mocks/` and `test/invariant/mirrors/` retain optimized IR artifacts.
  `test/unit/script/` also uses IR and deploys its own stack instead of inheriting `Base`. Compilation restrictions also
  constrain importers, so IR code in these profiles must not import `Base` or `test/utils/`.
- Tests without `via_ir` must not import `Perp`, `PerpFactory`, the linked `Perp*Logic` libraries, `PerpMock` or
  `PerpV2`: deploy them with `deployCode` and use their interfaces. `Base` types the protocol contracts by their
  interfaces; its markets run `PerpMock`, typed `IPerpMock`. Library suites inherit `Base`, seed `perp` through the
  mock's setters and call its library mirrors. Add a mirror rather than an import. The invariant harness deploys through
  `hevm.getCode` and calls library mirrors on a standalone `PerpMock`, which `test/invariant/mirrors/` imports for the
  `echidna` build. Legacy codegen reaches only 16 stack slots, so bundle harness locals into memory structs or split
  functions instead of reverting to IR.
- Regular builds and tests include `test/invariant/`, so `forge test` runs `EchidnaPropertiesInvariantTest`. The
  `echidna` profile builds the Echidna campaign with IR and links the libraries at the `echidna.yaml` addresses, since
  echidna_custom's `getCode` accepts only linked bytecode. Build `benchmark/` only under `benchmark`, which clears the
  compilation restrictions and reuses `Base` with production `Perp`.
- Follow the [Solidity Testing Handbook](https://www.soliditytestingbook.com/basic/integration-tests): unit tests own
  function guards, arithmetic and storage behavior, even with a market fixture. Integration tests exercise real product
  contracts together; do not mock product modules or repeat unit-owned internal logic. Document external oracle and
  token fixtures as integration boundaries. Shared fixtures contain no test functions.
- Put unit tests in `test/unit/` and product integration scenarios in `test/integration/`. Keep fuzz suites in
  `test/fuzz/` and stateful campaigns in `test/invariant/`.
- Put deployment and upgrade script tests in `test/unit/script/`, even when they use real contracts.
- Name fuzz contracts `*FuzzTest` and Foundry invariant contracts `*InvariantTest` to preserve CI routing.
- No-market tests inherit `Defaults` and call `createUsers()` when needed. Reuse its constants, named users, parameter
  builders and module configurations instead of duplicating fixtures or addresses for existing actors.
- Keep module mocks under `test/mocks/`, one file per interface. Use named actors in their documented roles and label
  other deployed contracts with `vm.label`. Bound fuzz inputs instead of assuming an expressible range.
- Reuse `Base` liquidity and exact X64 capacity helpers. Assert full event payloads with `expectEmit` before the call;
  record logs only for snapshot-backed dry runs that need a value available only in an event.
- Keep shared arithmetic, accounting and accrual assertions in their owning suites. Entry-point tests assert their own
  settlement, checkpoints, accounting, custody and events; utilization owns capacity geometry.
- Prefer existing coverage and local simulations for tooling cleanup over new testing infrastructure.
- Bug regressions must fail with the bug reintroduced. Benchmark scenarios must enforce what their labels claim;
  preserve revision stamps and follow the benchmark-specific formatting workflow.
- Dependencies are pinned git submodules. Verify APIs against the checked-out revision; consult the invariant README for
  the required Echidna runtime.
- Preserve deployment order, deterministic address predictions, and their assertions when changing scripts.
