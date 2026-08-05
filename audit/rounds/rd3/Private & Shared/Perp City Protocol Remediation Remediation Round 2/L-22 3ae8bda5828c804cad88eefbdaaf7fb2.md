# L-22

'Name: CGBM stationary low-confidence regime decouples oracle moves from classifier confidence
*Criticality: Low
Category: Math
Researcher: Helix

#### **Description**

CGBM intentionally normalizes estimated conditional variance through sigma = SCALED_SIGMA_BASE / sqrt(varianceFactor). In a stationary balanced regime of fixed low-confidence predictions, variance converges proportionally to the squared transformed magnitude, so inverse scaling largely cancels that magnitude and weak reports retain configured per-report volatility. With Unbounded, a long alternating signed sequence plus per-update drift correction can substantially lower the realized index path and distort a dependent Perp's mark.

Impact: An honestly reporting but persistently uncertain classifier, especially when sequential signed reports are batch-relayed, can produce oracle volatility disproportionate to apparent confidence. The PoC demonstrates a below-1%-of-initial Unbounded index and material unrealized Perp mark/equity distortion after 1,200 reports, but no liquidation, realized loss, fund transfer, bad debt, or attacker profit. The explicit per-report normalization and documented cadence sensitivity limit this to a Low-severity calibration risk.

#### **Recommendation**

Document that stationary confidence magnitude can be canceled by variance normalization and provide deployment/signing guidance for minimum confidence, report cadence, and batch limits. If undesirable, cap the standardized innovation or sigma, and prefer Bounded transforms for persistently near-neutral classifiers.