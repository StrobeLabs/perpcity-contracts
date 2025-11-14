# Halmos Formal Verification

This directory contains the formal verification setup for Perp City using Halmos.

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