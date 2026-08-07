# Mechanism probes

55 Foundry files written by the mechanism-model agents to test economic hypotheses against a
live market rather than by reading code. They include both proofs-of-concept (`*PoC`, `*Econ`)
and refutations (`Refute*`, `*Refute`) — the refutations are as valuable as the PoCs, since
they record where an attack was tried and failed.

Kept out of the Foundry test path (`.bak` suffix) so `forge test` stays at 182 passing. To run
one, copy it into `test/` and drop the suffix.

10 of these fail as written. In every case the failure is the probe's setup not reaching its
intended scenario (`MarginRatioTooLow`, `PriceImpactTooHigh`, `InsufficientLiquidityToFill`),
not a protocol assertion. A probe that cannot construct its scenario is evidence about
reachability and worth revisiting rather than discarding.

Start with `ReconciliationProbes.t.sol.bak::test_probe_markIndexCancels` — it demonstrates on
chain that the mark price is invariant to the index level in steady state.
