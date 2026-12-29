# PerpCity [![Foundry][foundry-badge]][foundry] [![License: GPL][license-badge]][license]

[foundry]: https://getfoundry.sh/
[foundry-badge]: https://img.shields.io/badge/Built%20with-Foundry-FFDB1C.svg
[license]: ./LICENSE.md
[license-badge]: https://img.shields.io/badge/License-GPL--3.0--or--later-blue

[PerpCity](https://perp.city/) is a protocol for permissionless perpetual futures on anything an oracle can price. Each
market is a `Perp` contract trading against its own Uniswap V4 pool, with margin, fees, and payouts in USDC.

## Architecture

Anyone can create a market with `PerpFactory.createPerp`. It deploys the `Perp` as an upgradeable proxy and initializes
a Uniswap V4 pool behind `PerpGuardHook`, so only that `Perp` can trade in it. Inside the pool, two non-transferable
`AccountingToken`s stand in for the perp and USD. Users only ever hold USDC.

Makers provide concentrated liquidity and earn LP and utilization fees. Takers open leveraged longs and shorts against
it. Both pay or receive funding. Each position has one owner and is managed through the `Perp`:

- `openMaker`, `openTaker`
- `adjustMaker`, `moveMaker`, `adjustTaker`
- `liquidateMaker`, `liquidateTaker`
- `backstopMaker`, `backstopTaker`
- `touch`

Liquidation closes positions below the liquidation ratio. When it cannot execute, a backstopper adds margin and takes
over the position. `touch` accrues funding and fees without a trade.

Each market reads its index price from an oracle beacon and its configuration from five modules: `Pricing`, `Funding`,
`Fees`, `MarginRatios`, and `PriceImpact`. Payouts go through the market's `WithdrawalController`, which pays instantly
within a rate limit and escrows larger amounts for a challenge window.

> [!WARNING]
>
> Anyone can create a market with any modules, oracle, and admin keys. PerpCity is responsible only for the markets it
> deploys. See [TRUST_ASSUMPTIONS.md](./TRUST_ASSUMPTIONS.md).

## Repository Structure

```
src/
├── Perp.sol                  # one market: positions, margin, trades
├── PerpFactory.sol           # creates markets
├── PerpGuardHook.sol         # restricts each pool to its Perp
├── AccountingToken.sol
├── WithdrawalController.sol
├── ProtocolFeeManager.sol    # protocol fee and Perp implementation for new markets
├── ModuleRegistry.sol        # recommended modules
├── interfaces/
├── libraries/                # market logic
└── modules/                  # Pricing, Funding, Fees, MarginRatios, PriceImpact
script/                       # deployment, market creation, upgrades
test/
├── unit/
├── integration/
├── fuzz/
└── invariant/                # Echidna, see test/invariant/README.md
```

## Usage

Install [Foundry](https://getfoundry.sh/) and [just](https://just.systems/man/en/packages.html), then run `just` to
install dependencies.

For linting and Git hooks, install Node.js 24 and [Bun](https://bun.com/) 1.4.2, then run
`bun install --frozen-lockfile`.

```shell
forge build
forge test --no-match-path 'test/fork/**' --no-match-contract '(Fuzz|Invariant)Test$' # unit and integration
forge test --match-contract '(Fuzz|Invariant)Test$'                                 # fuzz and invariant
forge test --match-path 'test/fork/*.t.sol'                                        # fork
just invariant                                                                    # Echidna
```

To deploy, copy `.env.example` to `.env` and set `MNEMONIC`, `OWNER`, and the RPC URLs. Deploying, creating markets, and
upgrading are `just` recipes; run `just --list` and see the comments in the [`justfile`](./justfile).

## Security

[Guardian audit report (November 2026)](./audit/2026-11-09-Guardian.pdf)

Read [TRUST_ASSUMPTIONS.md](./TRUST_ASSUMPTIONS.md) before reviewing or reporting an issue. It lists the trusted roles,
parameter constraints, and intended behaviors that are out of scope.

## License

PerpCity is licensed under GPL-3.0-or-later. See [LICENSE.md](./LICENSE.md).
