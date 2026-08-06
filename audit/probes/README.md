# Empirical probes

Foundry tests written by the mechanism-model agents to test economic hypotheses against a
live market rather than by reading code — e.g. whether the index level cancels out of the
mark price, and whether a far-out-of-the-money maker can capture utilization rent without
bearing risk.

Kept out of the Foundry test path (`.bak` suffix) so `forge test` stays clean. To run one,
copy it back into `test/` and drop the suffix.

`ZZProbe2.t.sol::test_probe_badDebtLedger` reverts with `MarginTooLow()` — the probe failed
to construct its intended bad-debt scenario, which is itself evidence about reachability and
worth revisiting rather than discarding.
