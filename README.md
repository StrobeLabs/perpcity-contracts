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

Copy `.env.example` to `.env` and set `OWNER`, RPC URLs, external contract addresses, and
`ETHERSCAN_API_KEY` if verifying. Supported chains: `arbitrum`, `arbitrum-sepolia`.
Module parameters remain in `scripts/solidity/DeployProtocol.s.sol`.

Scripts select the broadcaster from nonzero `ETH_FROM`; otherwise they derive the first key from
`MNEMONIC`, falling back to the public test mnemonic when it is omitted. For a keystore or hardware wallet,
set `ETH_FROM` to that wallet's address and pass its Foundry wallet flags. `--sender` does not override
`ETH_FROM`. Use the test mnemonic only for local simulations.

```sh
cast wallet import deployer --interactive
# Set ETH_FROM to the imported wallet address in .env.
just deploy arbitrum-sepolia --account deployer
# After reviewing the simulation:
just deploy arbitrum-sepolia --account deployer --broadcast --verify
```

All recipes simulate by default and forward Foundry flags without changing argument boundaries.
They generate `cache/deploy-config/ExternalAddresses.sol` from the selected chain's environment variables
and remap `deploy-config/` to it. The checked-in address file contains local/test defaults.

The former `just deploy <contract> <chain>` command is replaced by `just deploy <chain> [flags...]`,
which deploys the full protocol stack. Use `forge create` directly for other individual contracts.

#### Markets and upgrades

```sh
# Configure PERP_*, module addresses, EMA_WINDOW, LATENCY, and withdrawal limits in .env.
just deploy-market arbitrum-sepolia --account deployer

# Check the deployed snapshot, then deploy a locked implementation (requires Node.js; enables FFI).
just deploy-implementation arbitrum-sepolia --account deployer

# Use the implementation address returned by its deployment after broadcasting it.
just set-implementation arbitrum-sepolia <factory> <implementation> --account deployer
just upgrade-market arbitrum-sepolia "[<proxy>,<proxy>]" <implementation> 0x --account deployer
```

Add `--broadcast` to send transactions, and `--verify` to verify new deployments. To migrate state during
an upgrade, replace `0x` with migration calldata. Each market upgrade and its migration are atomic;
a batch of markets is a sequence of separate transactions. The broadcaster must own each upgraded market,
and must own the ProtocolFeeManager to repoint the factory. Repointing affects only newly created markets.

Solidity scripts live in `scripts/solidity` and expose `run(...)`. The combined `deployAndSet` and
`deployAndUpgrade` entry points are replaced by separate deployment, repointing, and upgrade commands.

`just check-storage-layout` compares current source against `scripts/storage-layout/Perp.json`.
Before upgrading, verify that the target implementation matches the checked source and preserves storage:
this check does not certify arbitrary deployed bytecode, fixed-slot state, or field semantics.
Refresh the snapshot with `just storage-layout-snapshot` after deploying an implementation; it is not a CI check.

#### Building, Testing, Formatting etc.

`forge` should be used for building, testing, formatting, and other actions not found above. More information [here](https://getfoundry.sh/forge/overview).

Run deployment tooling checks with `node --test test/scripts/DeploymentTools.test.js` (requires Node.js,
Just, and Foundry). Script integration tests run with `forge test --match-contract PerpProxyScriptsTest`.

## License

This project is licensed under GPL-3.0.
