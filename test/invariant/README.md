### List of Invariants Implemented in [PerpProperties](./properties/PerpProperties.sol)

1. Solvency: usdc.balanceOf(perp) $`\ge`$ totalMargin + insurance + creatorFees + protocolFees, up to fee
   rounding dust

2. accountedTvl $`\le`$ tvlCap, up to the same fee rounding dust

3. Economic capacity matches current maker liquidity clipped to the cached strict band; it is not an OI limit.

4. Physical close capacity: oi.long $`\le`$ physicalCloseCapacity.long,
   oi.short $`\le`$ physicalCloseCapacity.short

5. The physical close-capacity ledger reconciles with two independent re-derivations at the current AMM price:
   - one over the Perp's active maker records
   - one walking the pool's tick bitmap and `liquidityNet`; also pins the rounding direction, i.e.
     longClose $`\le`$ derived, shortClose $`\ge`$ derived

6. Margin ratios are read live from the module, so its active tuples stay ordered
   init $`\ge`$ liq $`\ge`$ backstop on both sides

7. For an active position:
   - residual economic state (margin may be 0 when delta/liquidity remains)
   - positionOwner = handler-intended owner (holder at open, recipient after backstop)

8. For an active maker: tickLower < tickUpper

9. For a closed position: positionOwner = 0, never revived

10. Withdrawal controller:
    - bucket available $`\le`$ bucket capacity
    - $`\sum`$ pending claims' currentAmount = totalReserved
    - usdc.balanceOf(controller) $`\ge`$ totalReserved

11. Every handler revert carries a selector on that handler's allowlist (V4 `WrappedError` payloads are
    unwrapped before the check)

12. Conservation of aggregated trading PnL

13. Funding cannot create claims: settled + pending funding $`\ge -1`$ USDC atom. Protocol surplus remains
    within the existing rounding tolerance.

14. Cumulative realized deficits = insurance consumed + outstanding bad debt + cumulative bad debt repaid

14. Price-impact band, per accepted taker swap:
    - amm inside [mark(1 - δ), mark(1 + δ)] stays inside
    - amm outside only moves toward the mark, never past the far bound

15. badDebt > 0 $`\implies`$ insurance = 0 (equivalently insurance > 0 $`\implies`$ badDebt = 0)

16. nextPosId never decreases

17. $`\sum`$ taker delta.amount0 by side = oi

18. USDC in = usdc.balanceOf(perp) + usdc.balanceOf(controller) + payouts out, where payouts out are measured
    from recipient balance increases net of nominal ingress

19. sqrtPriceX96 $`\in`$ [MIN_SWAP_SQRT_PRICE, MAX_SWAP_SQRT_PRICE]; MIN_TICK $`\le`$ tick < MAX_TICK
    (the sell limit sits at MIN_TICK's price, slightly below MIN_SQRT_PRICE_X96, which the code never uses)

20. Closed position: margin = 0, delta = 0, liquidity = 0

21. Maker ticks: multiples of TICK_SPACING, within [MIN_TICK, MAX_TICK]

22. cumls (LP fee + utilization) and rates.lastTouch never decrease (against the pre-call snapshot)

23. Claim: currentAmount $`\le`$ originalAmount; recipient $`\ne`$ 0

24. Claim transitions: None $`\to`$ Pending $`\to`$ { Completed, Cancelled }, pinned statelessly: no minted
    claim is None, Cancelled $`\iff`$ currentAmount = 0, and #Completed = successful releases

25. Position transitions: closed $`\not\to`$ active, as on-chain owned ids = the store's active set

26. Position value, per active position: max(netExposure, perpDebt) $`\le`$ value $`\le`$ max(assets, liabilities),
    with (a0, a1) = delta and (perps, usd) = the range inventory at the pool price (0 for takers):
    - netExposure = |a0 + perps| $`\cdot`$ mark
    - perpDebt = max(-a0, 0) $`\cdot`$ mark
    - assets = perps $`\cdot`$ mark + usd + max(a0, 0) $`\cdot`$ mark + max(a1, 0)
    - liabilities = max(-a0, 0) $`\cdot`$ mark + max(-a1, 0)

27. $`\sum`$ active positions' preview equity $`\le`$ totalMargin + badDebt + 1 USDC atom.

28. FundingState equals the sum of active positions' raw perp balances (times $2^{96}$), maker inventory, and
    maker liquidity.

29. Settled + pending utilization charges cover allocated maker rewards + realized + pending reserve,
    with bounded rounding dust. Pending here uses stored cumulatives, matching recorded allocation events.

30. `collectSurplus` never pays more than the pre-call surplus max(0, usdc.balanceOf(perp) - accountedTvl): neither
    the returned amount nor the USDC that leaves the Perp exceeds that cap.
