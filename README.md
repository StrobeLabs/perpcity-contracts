# perp.city [![Foundry][foundry-badge]][foundry] [![License: GPL][license-badge]][license]

[foundry]: https://getfoundry.sh/
[foundry-badge]: https://img.shields.io/badge/Built%20with-Foundry-FFDB1C.svg
[license]: https://opensource.org/licenses/GPL-3.0
[license-badge]: https://img.shields.io/badge/License-GNU%20GPL-blue

[perp.city](https://perp.city/) allows permissionless perpetual swaps on anything.

## Usage

Ensure [just is installed](https://just.systems/man/en/packages.html).

#### Setup

```sh
just
```

#### Deploy

1. Copy `.env.example` to `.env` and configure:
   - `ETHERSCAN_API_KEY` - Get from [Etherscan](https://etherscan.io/apis) (works across all chains)
   - RPC URLs and external contract addresses for Arbitrum chains
   - For `Deploy.s.sol`: set `OWNER` in `.env`; module parameters are defined in the script

2. Import a wallet (this account will deploy the contract):

```sh
cast wallet import devKey --interactive
```

3. Deploy to a chain:

```sh
just deploy <contract-name> <chain> [constructor-args...]
```

Supported chains: `arbitrum`, `arbitrum-sepolia`

```sh
# Examples
just deploy PerpFactory arbitrum-sepolia
just deploy PerpFactory arbitrum
```

When `PerpFactory` is specified, `Deploy.s.sol` is run.

#### Markets and upgrades

- `script/DeployPerpProxy.s.sol` creates a market through the factory from the `PERP_*`, module, and withdrawal
  variables in `.env`.
- `script/UpgradePerpProxy.s.sol` upgrades markets you own to a new `Perp` implementation. `deployAndUpgrade`
  runs the storage-layout check first (needs `--ffi` and Node.js); `run` uses an already deployed implementation.
- `script/SetPerpImplementation.s.sol` points the factory at an implementation for new markets (protocol owner).
- `just check-storage-layout` checks `src/Perp.sol` against `script/storage-layout/Perp.json`, the deployed layout.
  Run it before upgrading markets; refresh the snapshot with `just storage-layout-snapshot` after deploying an
  implementation. Not part of CI.

#### Building, Testing, Formatting etc.

`forge` should be used for building, testing, formatting, and other actions not found above. More information [here](https://getfoundry.sh/forge/overview).

## License

This project is licensed under GPL-3.0.
