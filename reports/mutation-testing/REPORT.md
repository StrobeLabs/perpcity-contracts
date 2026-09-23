# MutationService results

Status: **complete**. Target: `add-tests-after-mutation-testing` at `41446114932b`, using the captured committed branch snapshot.

**520 mutants tested; 195 killed by tests; 0 survived; 325 invalid.**
Mutation score among compilable, conclusive mutants: **100.0%** (195/195). Invalid mutations and execution errors are excluded.

Completed files: 22/22. Timeout results: 0. Other errors: 0.

## Scope and validation

- Up to 25 mutants per source file (21 implementations plus arithmetic constants), using MutationService's original seven mutation operators and Gambit seed 0. Small files can have fewer candidates.
- Entire Foundry unit/fuzz suite: 762 tests across 74 suites. Standard and dynamic-linking baselines both passed; no test filters were applied.
- Foundry default profile and original per-test fuzz run annotations; fixed campaign fuzz seed 1. The 800,000-run CI profile and Echidna were not run.
- Solidity 0.8.30, Prague, via-IR, optimizer runs 1. Dynamic test linking was enabled only through an environment variable. All 21 production creation/runtime bytecodes matched the standard baseline build.
- MutationService skips validation while generating candidates; many generated changes fail Solidity type checking. They do not demonstrate test coverage.
- Mutations ran in isolated snapshots, with per-file source/test restoration checks. Production contracts and existing tests in the original checkout were not edited.
- A local runner adapter fixes CSV parsing, preserves full diagnostics, adds checkpoints, extends the timeout, and separates invalid/error results from genuine test kills. The upstream tool source is unchanged.

## Results by source

| Source | Tested | Killed | Survived | Invalid | State |
| --- | ---: | ---: | ---: | ---: | --- |
| `src/AccountingToken.sol` | 21 | 12 | 0 | 9 | complete |
| `src/ModuleRegistry.sol` | 5 | 5 | 0 | 0 | complete |
| `src/Perp.sol` | 25 | 6 | 0 | 19 | complete |
| `src/PerpFactory.sol` | 25 | 6 | 0 | 19 | complete |
| `src/PerpGuardHook.sol` | 25 | 1 | 0 | 24 | complete |
| `src/ProtocolFeeManager.sol` | 23 | 8 | 0 | 15 | complete |
| `src/WithdrawalController.sol` | 25 | 7 | 0 | 18 | complete |
| `src/libraries/Constants.sol` | 21 | 5 | 0 | 16 | complete |
| `src/libraries/PerpAmmLogic.sol` | 25 | 10 | 0 | 15 | complete |
| `src/libraries/PerpFundingLogic.sol` | 25 | 11 | 0 | 14 | complete |
| `src/libraries/PerpLiquidationLogic.sol` | 25 | 10 | 0 | 15 | complete |
| `src/libraries/PerpLogic.sol` | 25 | 11 | 0 | 14 | complete |
| `src/libraries/PerpPreviewLogic.sol` | 25 | 10 | 0 | 15 | complete |
| `src/libraries/PerpTickLogic.sol` | 25 | 13 | 0 | 12 | complete |
| `src/libraries/PerpUtilizationLogic.sol` | 25 | 6 | 0 | 19 | complete |
| `src/libraries/SafeBeaconIndex.sol` | 25 | 5 | 0 | 20 | complete |
| `src/libraries/SignedFixedPointMathLib.sol` | 25 | 4 | 0 | 21 | complete |
| `src/modules/Fees.sol` | 25 | 11 | 0 | 14 | complete |
| `src/modules/Funding.sol` | 25 | 12 | 0 | 13 | complete |
| `src/modules/MarginRatios.sol` | 25 | 13 | 0 | 12 | complete |
| `src/modules/PriceImpact.sol` | 25 | 14 | 0 | 11 | complete |
| `src/modules/Pricing.sol` | 25 | 15 | 0 | 10 | complete |
## Reproducibility

[Manifest and exact source hashes](/Users/shubham/StrobeLabs/add-tests-after-mutation-testing/cache/mutation-service/20260923-4144611-full/manifest.json), [configuration and runner notes](/Users/shubham/StrobeLabs/add-tests-after-mutation-testing/cache/mutation-service/20260923-4144611-full/README.md), [complete JSON results](/Users/shubham/StrobeLabs/add-tests-after-mutation-testing/cache/mutation-service/20260923-4144611-full/mutation-results.json), [survivor diagnostics](/Users/shubham/StrobeLabs/add-tests-after-mutation-testing/cache/mutation-service/20260923-4144611-full/survived-mutations.json), [source/test/dependency snapshot](/Users/shubham/StrobeLabs/add-tests-after-mutation-testing/cache/mutation-service/20260923-4144611-full/source-snapshot.tar.gz). Each contract folder contains the exact MutationService configuration, logs, checkpoints, generated mutant source, and Gambit diffs.

Tool revisions: [MutationService](https://github.com/GuardianOrg/MutationService/tree/1ae06b6cafd7e999423028afe47ae344641568d0) and [Gambit](https://github.com/Certora/gambit/tree/072ff4c6d747397f859e0a15a20fe1ff05672332).
