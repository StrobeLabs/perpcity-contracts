default:
    #!/usr/bin/env bash
    if ! command -v forge &> /dev/null; then
        echo "Foundry not found, installing..."
        curl -L https://foundry.paradigm.xyz | bash
        ~/.foundry/bin/foundryup
    fi
    forge install

# Deploy contract to mainnet or testnet
# Usage: just deploy <contract-name> <mainnet|testnet> [constructor-args...]
deploy contract-name network *args:
    #!/usr/bin/env bash
    set -e
    source .env 2>/dev/null || true

    # Check if devKey is set in cast wallet
    if ! cast wallet list | grep -q "devKey"; then
        echo "Error: devKey not found in cast wallet"
        echo "Run: cast wallet import devKey --interactive"
        exit 1
    fi

    # Check if BASESCAN_API_KEY is set
    if [ -z "$BASESCAN_API_KEY" ]; then
        echo "Error: BASESCAN_API_KEY environment variable not set in .env"
        exit 1
    fi

    # Set RPC URL based on network
    if [ "{{network}}" = "mainnet" ]; then
        rpc_url="https://base.org"
    elif [ "{{network}}" = "testnet" ]; then
        rpc_url="https://sepolia.base.org"
    else
        echo "Error: network must be 'mainnet' or 'testnet'"
        exit 1
    fi

    # Special handling for PerpManager contract
    if [ "{{contract-name}}" = "PerpManager" ]; then
        # Check required env vars for PerpManager
        if [ -z "$OWNER" ]; then
            echo "Error: OWNER environment variable not set in .env"
            exit 1
        fi
        if [ -z "$BEACON_REGISTRY" ]; then
            echo "Error: BEACON_REGISTRY environment variable not set in .env"
            exit 1
        fi

        # Use DeployPerpManager script
        cmd="forge script DeployPerpManager --rpc-url $rpc_url --account devKey --broadcast --verify --etherscan-api-key $BASESCAN_API_KEY -vv"
    else
        # Build command for regular contracts
        cmd="forge create {{contract-name}} --rpc-url $rpc_url --account devKey --broadcast --verify --etherscan-api-key $BASESCAN_API_KEY -vv"

        # Add constructor args if provided
        if [ -n "{{args}}" ]; then
            cmd="$cmd --constructor-args {{args}}"
        fi
    fi

    eval $cmd