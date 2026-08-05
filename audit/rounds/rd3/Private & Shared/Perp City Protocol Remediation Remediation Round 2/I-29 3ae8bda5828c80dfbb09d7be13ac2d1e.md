# I-29

'Name: z-clamping breaks exact martingale claim at finite Unbounded bounds
*Criticality: Info
Category: Informational
Researcher: Helix

#### **Description**

DGBM computes a two-point log-MGF correction assuming both counterfactual returns are fully applied. StandaloneBeacon subsequently clamps the corrected z value to Unbounded's finite bounds. At the upper bound, positive corrected increments are clipped while negative increments remain reachable; the lower bound has the mirrored behavior. DGBM state still advances on clipped observations. Consequently the documented unconditional equality E[exp(dz-c)|F]=1 does not hold at saturation, although clamping is an intentional tradeoff to avoid hidden latent movement and update freezes.

Impact: A saturated beacon has directional bias and can move discontinuously on reversal relative to the advertised martingale behavior. Practical exploitation is limited: the upper bound is roughly 485 million times the transform reference, the PoC seeds that extreme state rather than reaching it through realistic signed updates, relayers cannot choose future reports, and no Perp loss or liquidation is demonstrated. This is chiefly a specification and integration caveat for extreme boundary states.

#### **Recommendation**

Qualify the martingale guarantee for finite z bounds, or derive correction from the clamp-aware reachable branch returns. Document the intentional tradeoff between exact boundary martingality and immediate reversal responsiveness.