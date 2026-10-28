---
name: perp-mechanics
description:
  Trace and review PerpCity accounting, funding, capacity, position health, liquidation, pricing, and collateral flows
  using the current contracts and tests.
---

# PerpCity mechanics

Use this skill to locate the relevant implementation and reason about its economic effects. Read `AGENTS.md` for
repository conventions and `TRUST_ASSUMPTIONS.md` for intended behaviour and trust boundaries. The contracts, their
documentation, and tests are authoritative for current mechanics.

## Locate the implementation

Paths below are relative to the repository root. Read only the areas needed for the task.

| Area                                                                    | Start here                                                                     |
| ----------------------------------------------------------------------- | ------------------------------------------------------------------------------ |
| Entry points, ownership, and governance                                 | `src/Perp.sol`, `src/interfaces/IPerp.sol`                                     |
| Storage, units, and signs                                               | `src/libraries/Structs.sol`                                                    |
| Position actions, health, and accounting                                | `src/libraries/PerpLogic.sol`, `src/libraries/PerpMakerLogic.sol`              |
| Pool execution, fees, tick-dependent accounting, and loss socialization | `src/libraries/PerpAmmLogic.sol`                                               |
| Funding and utilization                                                 | `src/libraries/PerpFundingLogic.sol`, `src/libraries/PerpUtilizationLogic.sol` |
| Liquidation, backstop, and bad debt                                     | `src/libraries/PerpLiquidationLogic.sol`                                       |
| Previews                                                                | `src/libraries/PerpPreviewLogic.sol`                                           |
| Oracle and configurable pricing or risk rules                           | `src/libraries/SafeBeaconIndex.sol`, `src/modules/`, `src/interfaces/modules/` |
| USDC release and escrow                                                 | `src/WithdrawalController.sol`, its callers                                    |
| Independent accounting checks                                           | `test/invariant/properties/PerpProperties.sol`, handlers and their store       |

Follow callers and callees rather than assuming a file contains the whole operation. Inspect dependency implementations
when their rounding or callback behaviour matters.

## Reason about a change

- Separate mark-price valuation from AMM execution. A position's health does not by itself establish that closing it
  will fill or leave enough collateral after slippage and fees.
- Distinguish position equity, cash-backed collateral, accounted liabilities, and actual USDC custody. Derive their
  current relationship from the code; do not equate token balance with spendable margin.
- Trace settlement, state mutation, and token movement in order. Identify when funding, utilization, fees, insurance,
  and bad debt are charged, credited, reclassified, or paid.
- Check which capacity measure governs admission and which determines fee allocation. Evaluate both long and short
  effects when liquidity, open interest, or pool price changes.
- For cached rates or configuration, determine which values apply to the elapsed interval and which apply after the
  action. Compare previews with the corresponding write path.
- Inspect rounding direction and settlement order. Splitting a position or operation should not create unbacked claims,
  lose conservation, or unexpectedly block an exit.
- Evaluate health checks separately from liquidation execution and backstop restoration. Use the current modules and
  trust assumptions to distinguish a regression from intended behaviour.

## Verify and explain

Use the affected test partitions described in `AGENTS.md`. Prefer observable accounting and custody assertions over
tests that reproduce the implementation's calculations. For a bug fix, confirm the regression test fails when the bug is
reintroduced.

When changing a handler, check its flow accounting, reachable states, and property coverage. Distinguish static
evidence, existing tests, and independently reproduced failures in the report. Explain the mechanism and tradeoffs using
PerpCity positions and markets.

## Keep this skill stable

Routine contract changes do not require edits here. Update this skill when its reusable workflow or source navigation
becomes wrong, or when the user requests a change. Keep feature descriptions, exact formulas, thresholds, selectors,
storage-field inventories, and test-run budgets in the contracts and their maintained documentation rather than copying
them here.
