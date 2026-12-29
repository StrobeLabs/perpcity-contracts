default:
    #!/usr/bin/env bash
    if ! command -v forge &> /dev/null; then
        echo "Foundry not found, installing..."
        curl -L https://foundry.paradigm.xyz | bash
        ~/.foundry/bin/foundryup
    fi
    forge install

# Deployment recipes take arbitrum or arbitrum-sepolia as <chain> and simulate unless --broadcast is passed;
# add --verify to verify new contracts. They sign with the first account of MNEMONIC, without a prompt, and
# share script/bash/pre-deploy.sh, which loads .env, imports the chain's addresses from
# src/config/ExternalAddresses.sol through cache/deploy-config/, and forwards arguments to Forge.
#
# Repointing the factory requires the ProtocolFeeManager owner and affects only markets created afterwards;
# upgrades require each market's owner. Each market upgrade and its migration are atomic, but deploying an
# implementation and repointing or upgrading are separate transactions, even within one recipe.
#
# The scripts in script/ also run through forge script directly (UpgradePerpProxy.deployAndUpgrade needs
# --ffi). First generate the configuration for the target chain through a recipe simulation, then pass
# --remappings deploy-config/=cache/deploy-config/. An RPC URL alone does not select the addresses: Foundry
# otherwise uses the Arbitrum Sepolia defaults in src/config/ExternalAddresses.sol.

# Protocol module parameters are defined in script/Deploy.s.sol.
# Simulate the protocol deployment
[positional-arguments]
deploy chain *args:
    bash script/bash/pre-deploy.sh deploy "$@"

# Run deploy with --broadcast; add --verify to verify new contracts
[positional-arguments]
deploy-and-broadcast chain *args:
    bash script/bash/pre-deploy.sh deploy "$@" --broadcast

# Reads the market values documented in .env.example; size withdrawal limits per TRUST_ASSUMPTIONS.md 3.5.
# Create a market from the environment configuration
[positional-arguments]
deploy-market chain *args:
    bash script/bash/pre-deploy.sh deploy-market "$@"

# The module recipes take the constructor arguments after the owner, which comes from OWNER; src/modules/ documents
# their units. Values scaled by 1e18 can be written as 0.8ether. Quote tuples. The modules accept unsafe combinations:
# check the values against TRUST_ASSUMPTIONS.md section 2 before broadcasting.
# lp_fee_config is '(startFee,targetFee,liquidityDecay,volatilityScaler,maxFeeMultiplier)'.
# Deploy a Fees module
[positional-arguments]
deploy-fees chain creator_fee insurance_fee lp_fee_config target_utilization slope_before_target slope_after_target liq_fee *args:
    bash script/bash/pre-deploy.sh deploy-fees "$@"

# Deploy a Funding module; 0 0 stops funding, for retiring markets
[positional-arguments]
deploy-funding chain max_funding_per_day funding_rate_multiplier *args:
    bash script/bash/pre-deploy.sh deploy-funding "$@"

# The ratios are '(init,liq,backstop)' and update_delay is in seconds.
# Deploy a MarginRatios module
[positional-arguments]
deploy-margin-ratios chain update_delay maker_ratios taker_ratios *args:
    bash script/bash/pre-deploy.sh deploy-margin-ratios "$@"

# Deploy a PriceImpact module
[positional-arguments]
deploy-price-impact chain price_impact_bound *args:
    bash script/bash/pre-deploy.sh deploy-price-impact "$@"

# Deploy a Pricing module
[positional-arguments]
deploy-pricing chain max_premium_ratio *args:
    bash script/bash/pre-deploy.sh deploy-pricing "$@"

# Deploy a locked implementation and repoint the factory in one invocation
[positional-arguments]
deploy-and-set chain factory *args:
    bash script/bash/pre-deploy.sh deploy-and-set "$@"

# Quote the proxy array and use 0x for no migration.
# Invokes script/js/check-storage-layout.js through FFI; 0x01 signals a compatible layout.
# Check storage, deploy an implementation, and upgrade owned markets (requires Node.js)
[positional-arguments]
deploy-and-upgrade chain proxies data *args:
    bash script/bash/pre-deploy.sh deploy-and-upgrade "$@"

# Repoint the factory for new markets; deployed markets are unaffected
[positional-arguments]
set-implementation chain factory implementation *args:
    bash script/bash/pre-deploy.sh set-implementation "$@"

# Upgrade owned markets; quote the proxy array and use 0x for no migration
[positional-arguments]
upgrade-market chain proxies implementation data *args:
    bash script/bash/pre-deploy.sh upgrade-market "$@"

# Commit hash for custom echidna from https://github.com/GuardianAudits/echidna_custom.
ECHIDNA_PIN := "43ad62a8cb9b818129526b715094435562cf4d28"

_echidna_bin:
    #!/usr/bin/env bash
    set -euo pipefail
    bin="${ECHIDNA_BIN:-}"
    if [ -z "$bin" ]; then
      bin="$(command -v echidna || true)"
    fi
    if [ -z "$bin" ]; then
      echo "echidna_custom not on PATH. Install the fork (stock brew echidna is the wrong binary):" >&2
      echo "  nix profile install github:GuardianAudits/echidna_custom/{{ ECHIDNA_PIN }}#echidna-redistributable" >&2
      echo "Or: ECHIDNA_BIN=/path/to/fork/echidna just invariant" >&2
      exit 1
    fi
    if ! "$bin" --help 2>&1 | grep -q -- '--mcp'; then
      echo "Refusing $bin: not GuardianAudits/echidna_custom (no --mcp flag; stock Echidna lacks Foundry cheatcodes)." >&2
      echo "  nix profile install github:GuardianAudits/echidna_custom/{{ ECHIDNA_PIN }}#echidna-redistributable" >&2
      echo "  ECHIDNA_BIN=/path/to/fork/echidna just invariant" >&2
      exit 1
    fi
    echo "$bin"

_echidna_run *args:
    #!/usr/bin/env bash
    set -euo pipefail
    bin="$(just _echidna_bin)"
    export HEVM_ARTIFACTS_ROOT="${HEVM_ARTIFACTS_ROOT:-$PWD/out}"
    export ECHIDNA_ARTIFACTS_ROOT="${ECHIDNA_ARTIFACTS_ROOT:-$PWD/out}"
    export HEVM_SOLC_VERSION="${HEVM_SOLC_VERSION:-0.8.30}"
    FOUNDRY_PROFILE=echidna "$bin" . --contract EchidnaTester --config echidna.yaml {{ args }}

# Gas benchmarks: rewrites the Markdown tables in benchmark/results/, stamped with the commit they ran on
benchmark *args:
    #!/usr/bin/env bash
    set -euo pipefail
    commit="$(git rev-parse --short HEAD)"
    # Uncommitted changes to anything that affects gas mark the stamp dirty.
    if [ -n "$(git status --porcelain -- src test lib benchmark foundry.toml ':!benchmark/results' ':!benchmark/scripts')" ]; then
        commit="$commit-dirty"
    fi
    BENCHMARK_COMMIT="$commit" FOUNDRY_PROFILE=benchmark forge test {{ args }}
    bunx prettier --write --cache --log-level warn benchmark/results/*.md

# Reruns the benchmarks and compares per-function average gas against the current tables
benchmark-compare:
    node benchmark/scripts/compare.js

# Report and check runtime and initcode sizes for deployable contracts and libraries under src/
sizes:
    #!/usr/bin/env bash
    set -euo pipefail
    # Cached builds can leave artifacts behind after contracts are renamed or removed.
    artifacts="$(mktemp -d)"
    trap 'rm -rf "$artifacts"' EXIT
    forge build src --profile default --ast --no-cache --out "$artifacts" --skip 'test/**' --skip 'script/**'
    node script/js/contract-sizes.js "$artifacts"

# Compares current source only; verify the target implementation matches that source.
# Does not check arbitrary deployed bytecode, fixed-slot state, or field semantics. Run explicitly; not a CI check.
# Before upgrading markets: the Perp layout must only append to script/storage-layout/Perp.json (deployed layout)
check-storage-layout:
    node script/js/check-storage-layout.js

# After deploying an implementation: refresh the snapshot
storage-layout-snapshot:
    #!/usr/bin/env bash
    set -euo pipefail
    snapshot="script/storage-layout/Perp.json"
    temporary="$(mktemp "$snapshot.XXXXXX")"
    trap 'rm -f "$temporary"' EXIT
    forge inspect src/Perp.sol:Perp storage-layout --json --skip 'test/**' --skip 'script/**' > "$temporary"
    mv "$temporary" "$snapshot"

invariant:
    just _echidna_run

# Pull requests and pushes to main: the timeout bounds the campaign before the test limit
invariant-ci:
    # Use the available CI cores for more work throughout the full campaign.
    just _echidna_run --test-limit 64000 --timeout 240 --disable-slither --workers 8

# Deep run (ci-deep.yml): Mon/Wed/Fri on main, or dispatched manually
invariant-deep:
    just _echidna_run --test-limit 1000000 --timeout 3600 --disable-slither

GLOBS_SOLIDITY := "{benchmark,script,src,test}/**/*.sol"

# Run all code checks
full-check:
    just solhint-check
    just fmt-check
    just prettier-check

# Run all code fixes
full-write:
    just fmt-write
    just solhint-write
    just fmt-write
    just prettier-write

solhint-check:
    bunx solhint --cache "{{ GLOBS_SOLIDITY }}"

solhint-write:
    bun script/js/solhint-write.js --cache "{{ GLOBS_SOLIDITY }}"

fmt-check:
    forge fmt --check src script test benchmark

fmt-write:
    forge fmt src script test benchmark

prettier-check:
    bunx prettier --check --cache --log-level warn .

prettier-write:
    bunx prettier --write --cache --log-level warn .
