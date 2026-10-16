# perp.city [![Foundry][foundry-badge]][foundry] [![License: GPL][license-badge]][license]

[foundry]: https://getfoundry.sh/
[foundry-badge]: https://img.shields.io/badge/Built%20with-Foundry-FFDB1C.svg
[license]: https://opensource.org/licenses/GPL-3.0
[license-badge]: https://img.shields.io/badge/License-GNU%20GPL-blue

[perp.city](https://perp.city/) allows permissionless perpetual swaps on anything.

## Usage

Ensure [just is installed](https://just.systems/man/en/packages.html).

### Setup

Run `just` to install dependencies. Copy `.env.example` to `.env` and configure `OWNER`, RPC URLs,
and external addresses. Set `ETHERSCAN_API_KEY` if verifying contracts.

### Deployment

`<chain>` is `arbitrum` or `arbitrum-sepolia`. Deployment commands simulate by default, except
`deploy-and-broadcast`. Add `--broadcast` to send transactions and `--verify` to verify new contracts.

| Command | Purpose |
| --- | --- |
| `just deploy <chain> [flags...]` | Deploy the full protocol through `script/Deploy.s.sol`. |
| `just deploy-and-broadcast <chain> [flags...]` | Run `deploy` with `--broadcast`. |

The default keystore is `devKey`; pass `--account`, `--private-key`,
`--ledger`, or other Foundry wallet flags to select another wallet.

```sh
cast wallet import devKey --interactive
just deploy arbitrum-sepolia
just deploy-and-broadcast arbitrum-sepolia --verify
```

Protocol module parameters are defined in `script/Deploy.s.sol`.

### Markets and upgrades

| Command | Purpose |
| --- | --- |
| `just deploy-market <chain> [flags...]` | Create a market using `.env` values documented in `.env.example`. |
| `just deploy-and-set <chain> <factory> [flags...]` | Deploy an implementation and make it the factory default for new markets. |
| `just deploy-and-upgrade <chain> <proxies> <data> [flags...]` | Check storage, deploy an implementation, and upgrade the specified markets. Requires Node.js. |
| `just set-implementation <chain> <factory> <implementation> [flags...]` | Repoint the factory to an existing implementation. |
| `just upgrade-market <chain> <proxies> <implementation> <data> [flags...]` | Upgrade markets to an existing implementation. |

Quote `<proxies>` as an array, for example `"[0x...,0x...]"`. Use `0x` for `<data>` when no migration is
needed. The broadcaster must own each upgraded market and must own the ProtocolFeeManager to repoint
the factory. Repointing affects only newly created markets. See `TRUST_ASSUMPTIONS.md` 3.5 for sizing
market withdrawal limits.

Each market upgrade and its migration are atomic. Implementation deployment and factory updates or
market upgrades are separate transactions, even when run through one combined command.

Solidity scripts live in `script/` and can also be called with `forge script`;
`UpgradePerpProxy.deployAndUpgrade` requires `--ffi`.

For direct Forge calls, first generate the configuration for the target chain through a Just deployment
simulation, then pass `--remappings deploy-config/=cache/deploy-config/`. An RPC URL alone does not select
the deployment addresses: Foundry otherwise uses the local/test defaults in
`src/config/ExternalAddresses.sol`, whose USDC address is used by the test-token fixtures rather than
the network USDC addresses in `.env.example`.

See the `justfile` for storage-layout commands, snapshot maintenance, and shared deployment tooling.

### Development

`forge` should be used for building, testing, formatting, and other actions not found above. More information [here](https://getfoundry.sh/forge/overview).

## License

This project is licensed under GPL-3.0.
