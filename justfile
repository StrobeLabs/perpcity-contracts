default:
    #!/usr/bin/env bash
    if ! command -v forge &> /dev/null; then
        echo "Foundry not found, installing..."
        curl -L https://foundry.paradigm.xyz | bash
        ~/.foundry/bin/foundryup
    fi
    forge install

# Deploy contract to a chain (base, base-sepolia, arbitrum, arbitrum-sepolia)
# Usage: just deploy <contract-name> <chain> [constructor-args...]
deploy contract-name chain *args:
    #!/usr/bin/env bash
    set -e
    source .env 2>/dev/null || true

    # Check if devKey is set in cast wallet
    if ! cast wallet list | grep -q "devKey"; then
        echo "Error: devKey not found in cast wallet"
        echo "Run: cast wallet import devKey --interactive"
        exit 1
    fi

    if [ "{{contract-name}}" = "PerpFactory" ]; then
        # PerpFactory deployments use the full deploy script because the factory
        # depends on freshly deployed accounting token, fee manager, and modules.
        cmd="forge script script/Deploy.s.sol:Deploy --rpc-url {{chain}} --account devKey --broadcast --verify -vv"
    else
        # Build command for regular contracts
        cmd="forge create {{contract-name}} --rpc-url {{chain}} --account devKey --broadcast --verify -vv"

        # Add constructor args if provided
        if [ -n "{{args}}" ]; then
            cmd="$cmd --constructor-args {{args}}"
        fi
    fi

    eval $cmd
