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

1. Ensure an `.env` contain a `BASESCAN_API_KEY` from [BaseScan](https://basescan.org/).

2. Ensure a wallet is imported. This is the account that will deploy the contract.

```sh
cast wallet import devKey --interactive
```

3. Find the name of the contract you wish to deploy, and prepare constructor arguments if there are any.

```sh
just deploy <contract-name> <mainnet|testnet> [constructor-args...]
# for example: just deploy PerpManager testnet
```

#### Building, Testing, Formatting etc.

`forge` should be uses for building, testing, formatting, and other actions not found above. More information [here](https://getfoundry.sh/forge/overview).

Note: If deploying `PerpManager`, `OWNER` and `BEACON_REGISTRY` addresses should be set in `.env`.

## License

This project is licensed under GPL-3.0.
