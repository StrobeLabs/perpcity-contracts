# I-17

'Name: The V4 donation callback is unreachable from production Perp flows
*Criticality: Info
Category: Superfluous Code
Researcher: Helix

#### **Description**

Perp.unlockCallback implements a DONATE action and PerpGuardHook enables beforeDonate, but every production PoolManager unlock initiated by Perp encodes only MODIFY_LIQUIDITY or SWAP. Direct external donations are rejected because the hook authorizes only the registered Perp. Perp.donate is instead a USDC solvency contribution and does not invoke PoolManager.donate. Thus the V4 donation branch and hook permission are unused; LP fees are tracked by separate Perp-side fee-growth accounting.

Impact: There is no demonstrated fund loss or LP accounting failure. The deployment carries unused callback code and an unnecessary hook permission, while documentation describing V4 donation-based LP fee routing does not match the implemented call graph.

#### **Recommendation**

Remove the DONATE callback branch and beforeDonate permission if they are not planned, or connect the intended production fee flow to PoolManager.donate. Update documentation to describe the actual Perp-side LP fee-growth mechanism.