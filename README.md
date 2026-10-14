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
Module parameters remain in `script/Deploy.s.sol`.

`just deploy <contract> <chain> [constructor arguments...] [Foundry flags...]` keeps the existing
command syntax. `PerpFactory` deploys the full protocol stack; other contract names or `path:Contract`
identifiers deploy individual contracts. Put positional constructor arguments before flags, or use
Foundry's `--constructor-args` / `--constructor-args-path` flags.

```sh
cast wallet import devKey --interactive
just deploy PerpFactory arbitrum-sepolia
# After reviewing the simulation, send transactions and optionally verify:
just deploy-and-broadcast PerpFactory arbitrum-sepolia --verify
# Individual contract, with a constructor argument:
just deploy src/ModuleRegistry.sol:ModuleRegistry arbitrum-sepolia <owner>
```

`deploy-and-broadcast` is `deploy` with `--broadcast` added. Other recipes also simulate by default;
add `--broadcast` to send transactions and `--verify` to verify new contracts. The default keystore is
`devKey`, as before. Pass Foundry wallet flags such as `--account deployer`, `--private-key`, or `--ledger`
to select another wallet. Scripts use Foundry's broadcaster selection, without a separate mnemonic fallback.

All recipes preserve argument quoting, generate `cache/deploy-config/ExternalAddresses.sol` from the
selected chain's environment variables, and remap `deploy-config/` to it. The checked-in address file
contains local/test defaults.

#### Markets and upgrades

```sh
# Configure PERP_*, module addresses, EMA_WINDOW, LATENCY, and withdrawal limits in .env.
just deploy-market arbitrum-sepolia
# Deploy an implementation and set it as the factory default in one invocation:
just deploy-and-set arbitrum-sepolia <factory>
# Check storage, deploy an implementation, and upgrade markets in one invocation (requires Node.js):
just deploy-and-upgrade arbitrum-sepolia "[<proxy>,<proxy>]" 0x
# Use an already deployed implementation:
just set-implementation arbitrum-sepolia <factory> <implementation>
just upgrade-market arbitrum-sepolia "[<proxy>,<proxy>]" <implementation> 0x
```

Solidity scripts live directly in `script/`. The existing `Deploy.run()`, `DeployPerpProxy.run()`,
`SetPerpImplementation.deployAndSet(factory)`, and `UpgradePerpProxy.deployAndUpgrade(proxies, data)`
entry points remain available through `forge script`; the combined upgrade requires `--ffi`.
There is no need to deploy an implementation in a separate command before calling the combined helpers.

Replace `0x` with migration calldata when needed. Each market upgrade and its migration are atomic.
Implementation deployment and factory updates or market upgrades are separate transactions, even when
run through one combined command. The broadcaster must own each upgraded market, and must own the
ProtocolFeeManager to repoint the factory. Repointing affects only newly created markets.

`just check-storage-layout` compares current source against `script/storage-layout/Perp.json`.
Before upgrading, verify that the target implementation matches the checked source and preserves storage:
this check does not certify arbitrary deployed bytecode, fixed-slot state, or field semantics.
Refresh the snapshot with `just storage-layout-snapshot` after deploying an implementation; it is not a CI check.

#### Building, Testing, Formatting etc.

`forge` should be used for building, testing, formatting, and other actions not found above. More information [here](https://getfoundry.sh/forge/overview).

## License

This project is licensed under GPL-3.0.
