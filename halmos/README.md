# Halmos Formal Verification

This directory contains the formal verification setup for Perp City using Halmos.

You will need to use the version of the codebase at commit: `86691cdf0f29803a623a4d1ea700763d8f1cd7ae`

In addition, you need to:
- include the `halmos-cheatcodes` submodule:
```
cd lib && git submodule add https://github.com/a16z/halmos-cheatcodes.git
```

- update `foundry.toml` to include the `halmos` configuration:
```
kindventures@kids-MBP halmos % diff foundry.toml ../foundry.toml
13,14c13
<   "@uniswap/v4-core/=lib/v4-core/",
<   "@halmos-cheatcodes/=lib/halmos-cheatcodes/"
---
>   "@uniswap/v4-core/=lib/v4-core/"
59,72c58
<   no_storage_caching = true # Disable storage caching
<
< # Halmos configuration for symbolic execution
< [profile.halmos]
<   src = "src"
<   test = "halmos"
<   via_ir = true
<   optimizer = true
<   optimizer_runs = 10000
<   solver_timeout_ms = 0
<   solver_max_memory = 0
<   loop_bound = 2
<   unroll_bound = 3
<   extra_output=["storageLayout", "metadata", "evm.bytecode.sourceMap"]
---
>   no_storage_caching = true # Disable storage caching
\ No newline at end of file
```

## Setup and Running Tests

To reproduce the formal verification outcomes, follow these steps in order:

### 1. Build the Docker Container

```bash
make build-dockerfile
```

This will create a Docker image named `perpcityhalmos` with the Halmos environment configured.

### 2. Run the Container

```bash
make run-container
```

### 3. Run the Formal Verification Tests

Inside the container, run:

```bash
make test-halmos
```

#### Loop Unrolling Argument

The `test-halmos` target uses the `LOOP` variable to control loop unrolling depth. By default, `LOOP=2`. You can override this value when running the test:

```bash
make test-halmos LOOP=4
```

The test will:
- Run Halmos symbolic execution on the `PerpManagerHalmosTest` contract
- Generate output files in `halmos/out/`
- Output summary on results

### Output

Test results and logs are saved to `halmos/out/` (see `deliverables.zip` for example):
- `halmos_test.json`: JSON output of test results
- `halmos_test.log`: Full test log
- `coverage.log`: Coverage information
- `smt/`: SMT query dumps

For more context and overview, please refer to the PDF for full details.
