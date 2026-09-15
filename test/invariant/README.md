### List of Invariants Implemented in [PerpProperties](./properties/PerpProperties.sol)

1. Solvency: usdc.balanceOf(perp) $`\ge`$ totalMargin + insurance + creatorFees + protocolFees

2. accountedTvl $`\le`$ tvlCap

3. Open interest: oi.long $`\le`$ cap.long, oi.short $`\le`$ cap.short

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

13. Cumulative realized deficits = insurance consumed + outstanding bad debt + cumulative bad debt repaid

14. Price-impact band, per accepted taker swap:
    - amm inside [mark(1 - δ), mark(1 + δ)] stays inside
    - amm outside only moves toward the mark, never past the far bound

### New Invariants (not yet implemented)

1. One of the following must be true:
   - badDebt > 0 $`\implies`$ insurance = 0
   - insurance > 0 $`\implies`$ badDebt = 0

2. nextPosId never decreases

3. $`\sum`$ taker delta.amount0 by side = oi; $`\sum`$ maker capacity by side = cap

4. USDC in = usdc.balanceOf(perp) + usdc.balanceOf(controller) + payouts out

5. activeCount + closedCount = openCallCount

6. sqrtPriceX96 $`\in`$ [MIN_SQRT_PRICE_X96, MAX_SWAP_SQRT_PRICE]; tick < MAX_TICK

7. fairPrice $`\in`$ index $`\pm`$ maxPremiumRatio

8. Closed position: margin = 0, delta = 0, liquidity = 0

9. Maker ticks: multiples of TICK_SPACING, within [MIN_TICK, MAX_TICK]

10. cumls (LP fee + utilization) and rates.lastTouch never decrease

11. Claim: currentAmount $`\le`$ originalAmount; recipient $`\ne`$ 0

12. Claim transitions: None $`\to`$ Pending $`\to`$ { Completed, Cancelled }

13. Position transitions: closed $`\not\to`$ active
