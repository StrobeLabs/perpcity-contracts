# PerpCity [![Foundry][foundry-badge]][foundry] [![License: GPL][license-badge]][license]

[foundry]: https://getfoundry.sh/
[foundry-badge]: https://img.shields.io/badge/Built%20with-Foundry-FFDB1C.svg
[license]: ./LICENSE.md
[license-badge]: https://img.shields.io/badge/License-GPL--3.0--or--later-blue

[PerpCity](https://perp.city/) is a protocol for permissionless perpetual futures on anything an oracle can price.
Each market is a `Perp` contract with its own Uniswap V4 pool. Makers provide concentrated liquidity, and takers open
leveraged longs and shorts against it. Margin, fees, and payouts are all in USDC. Positions are valued at a mark price
derived from the oracle index, and funding keeps the pool price close to that index.

## Architecture

```mermaid
flowchart LR
    Factory[PerpFactory] -->|ERC1967Proxy| Perp
    Perp -.->|delegatecall| Impl["Perp implementation (UUPS)"]
    Factory -->|clones| Tokens["AccountingToken ×2"]
    Factory -->|clone| Controller[WithdrawalController]
    Factory -->|initializes| Pool[(Uniswap V4 pool)]
    Factory -->|registers Perp| Hook[PerpGuardHook]
    Hook -.->|gates| Pool
    Perp -->|swap / modifyLiquidity| Pool
    Perp -->|reads| Modules[Beacon + modules]
    Perp -->|USDC payouts| Controller
```

| Contract               | Role                                                                                       |
| ---------------------- | ------------------------------------------------------------------------------------------ |
| `PerpFactory`          | Deploys new markets, open to anyone                                                        |
| `Perp`                 | Runs one market, with its positions, margin, accounting, and trades                        |
| `PerpGuardHook`        | Uniswap V4 hook that lets only the factory create pools and only each pool's `Perp` use it |
| `AccountingToken`      | Valueless, non-transferable tokens that stand in for perps and USD inside the pool         |
| `WithdrawalController` | Rate-limits and escrows USDC payouts for one market                                        |
| `ProtocolFeeManager`   | Sets the protocol fee (at most 1%) and the `Perp` implementation for new markets           |
| `ModuleRegistry`       | Lists the modules PerpCity recommends, without restricting which ones markets use          |

Each market is an ERC-1967 proxy of a shared UUPS `Perp` implementation, and its owner can upgrade it. The accounting
tokens and the withdrawal controller are minimal clones and cannot be upgraded.

`createPerp` charges no fee. It initializes the market's pool at the oracle index, with a pool fee of zero and
`PerpGuardHook` as the hook. It then registers the `Perp` as the only address allowed to swap, modify liquidity, or
donate. Users only ever hold USDC. The accounting tokens stay inside the `PoolManager` as claims held by the `Perp`,
and `Perp` charges every fee itself, in USDC.

Each market reads its configuration from six trusted modules: an oracle beacon for the index, `Pricing` for the mark,
`Funding`, `Fees`, `MarginRatios`, and `PriceImpact` for the price band that swaps must stay within. The market owner's
actions take effect immediately, while the governor is expected to be a timelock. See [TRUST_ASSUMPTIONS.md][trust].

> [!WARNING]
>
> Anyone can create a market with any modules, oracle, and admin keys. PerpCity is responsible only for the markets it
> deploys. See [Actors and trust][trust-actors].

## Positions

Makers post USDC margin against a liquidity range and earn LP and utilization fees. Takers post USDC margin and buy or
sell perps from the pool. Both pay or receive funding. Every position has a single owner and cannot be transferred.

| Action    | Functions                                 | Caller | Effect                                                                                |
| --------- | ----------------------------------------- | ------ | ------------------------------------------------------------------------------------- |
| Open      | `openMaker`, `openTaker`                  | Anyone | Deposits margin and adds liquidity or trades, if the position meets the initial ratio |
| Adjust    | `adjustMaker`, `moveMaker`, `adjustTaker` | Owner  | Changes margin, liquidity, or exposure, and pays out the remaining equity on close    |
| Liquidate | `liquidateMaker`, `liquidateTaker`        | Anyone | Closes part or all of a position below the liquidation ratio, for a fee               |
| Backstop  | `backstopMaker`, `backstopTaker`          | Anyone | Adds margin to a position below the backstop ratio and takes it over                  |

Backstop is the fallback when liquidation cannot execute, for example when the closing swap would leave the price band.
The backstopper adds enough margin to bring the position back to the liquidation ratio, without trading, and becomes its
owner along with its remaining equity. Separately, keepers call the permissionless `touch()` so funding and fees keep
accruing even when nobody trades.

## Accounting

- A position holds USDC margin plus signed perp and USD balances. A positive balance is held and a negative one is owed.
- Equity is margin plus unrealized PnL at the mark, after pending funding and fees. Health is equity divided by
  position value, and it is checked against the initial, liquidation, and backstop ratios.
- Funding and fees accrue to global cumulatives. Each position settles its share lazily, on its next action.
- Takers pay swap fees (LP, creator, insurance, and protocol) and a daily utilization fee. Makers earn the LP and
  utilization fees.
- When a position closes with negative equity, the insurance reserve covers the loss. Anything the reserve cannot
  cover becomes bad debt, which is recovered through a pro-rata haircut on later payouts.
- The market's `WithdrawalController` pays out instantly within a rate limit. It holds larger payouts in escrow for a
  challenge window.

## Usage

Install [Foundry](https://getfoundry.sh/) and [just](https://just.systems/man/en/packages.html), then run `just` to
install dependencies.

### Development

```shell
forge build
forge test --no-match-contract '(Fuzz|Invariant)Test$'   # unit tests
forge test --match-contract '(Fuzz|Invariant)Test$'      # fuzz and invariant tests
just invariant                                           # Echidna (setup in test/invariant/README.md)
```

### Deployment

Copy `.env.example` to `.env` and set `OWNER` and the RPC URLs. Set `ETHERSCAN_API_KEY` if you want to verify
contracts. Fixed chain addresses are in [`src/config/ExternalAddresses.sol`](./src/config/ExternalAddresses.sol).
Deploying, creating markets, and upgrading are `just` recipes. Run `just --list` to see them. The comments in the
[`justfile`](./justfile) explain the arguments.

## Security

Read [TRUST_ASSUMPTIONS.md][trust] before you review or report an issue. It lists the trusted roles, the parameter
constraints, operational requirements, and the intended behaviours that are out of scope.

## License

PerpCity is licensed under GPL-3.0-or-later. See [LICENSE.md](./LICENSE.md).

[trust]: ./TRUST_ASSUMPTIONS.md
[trust-actors]: ./TRUST_ASSUMPTIONS.md#1-actors-and-trust
