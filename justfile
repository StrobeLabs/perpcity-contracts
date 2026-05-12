default:
    #!/usr/bin/env bash
    if ! command -v forge &> /dev/null; then
        echo "Foundry not found, installing..."
        curl -L https://foundry.paradigm.xyz | bash
        ~/.foundry/bin/foundryup
    fi
    forge install

# Deploy contract to a chain (base, base-sepolia, arbitrum, arbitrum-sepolia)

# Usage: just deploy <contract-name> <chain> [constructor-args...] [--verify]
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

    verify=""
    constructor_args=()
    for arg in {{ args }}; do
        if [ "$arg" = "--verify" ]; then
            verify="--verify"
        else
            constructor_args+=("$arg")
        fi
    done

    if [ "{{ contract-name }}" = "PerpFactory" ]; then
        # PerpFactory deployments use the full deploy script because the factory
        # depends on freshly deployed accounting token, fee manager, and modules.
        cmd=(forge script script/Deploy.s.sol:Deploy --rpc-url "{{ chain }}" --account devKey --broadcast -vv)
    else
        # Build command for regular contracts
        cmd=(forge create "{{ contract-name }}" --rpc-url "{{ chain }}" --account devKey --broadcast -vv)
    fi

    if [ -n "$verify" ]; then
        cmd+=("$verify")
    fi

    if [ "{{ contract-name }}" != "PerpFactory" ]; then
        # Add constructor args if provided
        if [ ${#constructor_args[@]} -gt 0 ]; then
            cmd+=(--constructor-args "${constructor_args[@]}")
        fi
    fi

    "${cmd[@]}"
