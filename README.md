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
| `just deploy <contract> <chain> [args...]` | Deploy the full protocol when `<contract>` is `PerpFactory`; otherwise deploy the selected contract. |
| `just deploy-and-broadcast <contract> <chain> [args...]` | Run `deploy` with `--broadcast`. |

Put positional constructor arguments before Foundry flags, or use `--constructor-args` /
`--constructor-args-path`. The default keystore is `devKey`; pass `--account`, `--private-key`,
`--ledger`, or other Foundry wallet flags to select another wallet.

For contracts with linked libraries, such as `Perp`, pass `--libraries path:Library:address` for each
deployed library. Protocol and combined deployment scripts deploy their libraries automatically.

```sh
cast wallet import devKey --interactive
just deploy PerpFactory arbitrum-sepolia
just deploy-and-broadcast PerpFactory arbitrum-sepolia --verify
just deploy src/ModuleRegistry.sol:ModuleRegistry arbitrum-sepolia <owner>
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

### Storage layouts

| Command | Purpose |
| --- | --- |
| `just check-storage-layout` | Compare current Perp source against the deployed layout in `script/storage-layout/Perp.json`. Run before upgrading. |
| `just storage-layout-snapshot` | Refresh the saved layout after deploying an implementation. |

Before upgrading, verify that the target implementation matches the checked source and preserves
storage. This check does not certify arbitrary deployed bytecode, fixed-slot state, or field semantics.
Storage-layout validation is not a CI check.

### Shared tooling

| Script | Purpose |
| --- | --- |
| [`script/bash/pre-deploy.sh`](script/bash/pre-deploy.sh) | Load chain configuration, generate deployment addresses, and run the requested Forge operation for the Just recipes. |
| [`script/js/check-storage-layout.js`](script/js/check-storage-layout.js) | Compare storage layouts and return `0x01` on success for the upgrade script's FFI check. |

Deployment recipes generate `cache/deploy-config/ExternalAddresses.sol` from the selected chain's
environment variables and remap `deploy-config/` to it. The checked-in address file contains local/test
defaults.

### Development

`forge` should be used for building, testing, formatting, and other actions not found above. More information [here](https://getfoundry.sh/forge/overview).

## License

This project is licensed under GPL-3.0.
