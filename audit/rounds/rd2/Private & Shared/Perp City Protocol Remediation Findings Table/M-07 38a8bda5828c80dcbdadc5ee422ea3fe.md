# M-07

'Name: Dust Signals Escape Variance Tracking
*Criticality: Medium
Category: Math
Client Status: Resolved
Guardian Status: Pending
Location: src/core/standalone/basefns/CGBM.sol:91-116
Researcher: Helix

**Description:**

A near-neutral prediction can produce a nonzero magnitude `m` while `m.mulWad(m)` rounds to zero. CGBM then adds the signal to `mUp` or `mDown` and increments `effectiveN`, but records no corresponding squared contribution in `fSqUp` or `fSqDown`. Repeated dust reports can therefore lower the measured variance and amplify a later ordinary report. Existing reproductions show material divergence in the resulting beacon index, which can propagate into downstream pricing, funding, and liquidation calculations.

**Recommendation:**

Use enough internal precision to preserve the squared contribution of every accepted nonzero magnitude. Alternatively, reject magnitudes below the minimum representable square or consistently treat them as zero across directional mass, squared mass, and effective sample size.