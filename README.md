# perp.city [![Foundry][foundry-badge]][foundry] [![License: GPL][license-badge]][license]

[foundry]: https://getfoundry.sh/
[foundry-badge]: https://img.shields.io/badge/Built%20with-Foundry-FFDB1C.svg
[license]: https://opensource.org/licenses/GPL-3.0
[license-badge]: https://img.shields.io/badge/License-GNU%20GPL-blue

[perp.city](https://perp.city/) allows permissionless perpetual swaps on anything.

## Usage

Ensure [just is installed](https://just.systems/man/en/packages.html).

### Setup

Run `just` to install dependencies. Copy `.env.example` to `.env` and configure `OWNER` and RPC URLs.
Fixed chain addresses live in `src/config/ExternalAddresses.sol`. Set `ETHERSCAN_API_KEY` if verifying contracts.

### Deployment

Deployment, market, upgrade, and storage-layout commands are `just` recipes. Run `just --list` to see them;
the comments in the `justfile` cover chains, wallets, arguments, and requirements.

### Development

`forge` should be used for building, testing, formatting, and other actions not found above. More information [here](https://getfoundry.sh/forge/overview).

## License

This project is licensed under GPL-3.0.
