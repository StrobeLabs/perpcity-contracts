### List of Invariants Implemented in [PerpProperties](./properties/PerpProperties.sol)

1. Solvency: usdc.balanceOf(perp) $`\ge`$ totalMargin + insurance + creatorFees + protocolFees, up to fee rounding dust

2. A deposit or donation with a positive amount must satisfy accountedTvl + amount $`\le`$ tvlCap, using the TVL before
   the transfer. This check has no rounding allowance. Administrators may lower the cap below existing TVL. Users can
   still withdraw above the cap.

3. Economic capacity matches current maker liquidity clipped to the cached strict band; it is not an OI limit.

4. Physical close capacity: oi.long $`\le`$ physicalCloseCapacity.long, oi.short $`\le`$ physicalCloseCapacity.short

5. The physical close-capacity ledger reconciles with two independent re-derivations at the current AMM price:
   - one over the Perp's active maker records
   - one walking the pool's tick bitmap and `liquidityNet`; also pins the rounding direction, i.e. longClose $`\le`$
     derived, shortClose $`\ge`$ derived

   The check also calculates how much open interest can close at each swap limit. All long open interest must fill. For
   shorts, the allowed unfilled amount is the ledger's excess over geometric depth, plus V4 rounding at each step and
   the gap of one in the encoded square root price at the upper limit.

6. Margin ratios are read live from the module, so its active tuples stay ordered init $`\ge`$ liq $`\ge`$ backstop on
   both sides

7. For an active position:
   - residual economic state (margin may be 0 when delta/liquidity remains)
   - positionOwner = handler-intended owner (holder at open, recipient after backstop)

8. For an active maker: tickLower < tickUpper

9. For a closed position: positionOwner = 0, never revived

10. Withdrawal controller:
    - bucket available $`\le`$ bucket capacity
    - $`\sum`$ pending claims' currentAmount = totalReserved
    - usdc.balanceOf(controller) $`\ge`$ totalReserved

11. Every handler revert must use a selector on that handler's allowlist. The check unwraps V4 `WrappedError` payloads.
    Taker adjustments that leave the position size unchanged or reduce it without reversing direction must not return
    physical capacity errors.

    Adjustments with no size change, long reductions and full short liquidations must not return
    `InsufficientLiquidityToFill`. Voluntary short reductions and partial short liquidations may return this error when
    the requested amount fits the ledger but exceeds executable depth. Price band and equity errors remain valid.

12. Conservation of aggregated trading PnL

13. Funding cannot create claims: settled + pending funding $`\ge -1`$ USDC atom. Protocol surplus remains within the
    existing rounding tolerance.

14. Cumulative realized deficits = insurance consumed + outstanding bad debt + cumulative bad debt repaid

15. Price-impact band, per accepted taker swap:
    - amm inside [mark(1 - δ), mark(1 + δ)] stays inside
    - amm outside only moves toward the mark, never past the far bound

16. badDebt > 0 $`\implies`$ insurance = 0 (equivalently insurance > 0 $`\implies`$ badDebt = 0)

17. nextPosId never decreases

18. $`\sum`$ taker delta.amount0 by side = oi

19. USDC in = usdc.balanceOf(perp) + usdc.balanceOf(controller) + payouts out, where payouts out are measured from
    recipient balance increases net of nominal ingress

20. sqrtPriceX96 $`\in`$ [MIN_SWAP_SQRT_PRICE, MAX_SWAP_SQRT_PRICE]; MIN_TICK $`\le`$ tick < MAX_TICK (the sell limit
    sits at MIN_TICK's price, slightly below MIN_SQRT_PRICE_X96, which the code never uses)

21. Closed position: margin = 0, delta = 0, liquidity = 0

22. Maker ticks: multiples of TICK_SPACING, within [MIN_TICK, MAX_TICK]

23. cumls (LP fee + utilization) and rates.lastTouch never decrease (against the pre-call snapshot)

24. Claim: currentAmount $`\le`$ originalAmount; recipient $`\ne`$ 0

25. Claim transitions: None $`\to`$ Pending $`\to`$ { Completed, Cancelled }, pinned statelessly: no minted claim is
    None, Cancelled $`\iff`$ currentAmount = 0, and #Completed = successful releases

26. Position transitions: closed $`\not\to`$ active, as on-chain owned ids = the store's active set

27. Position value, per active position: max(netExposure, perpDebt) $`\le`$ value $`\le`$ max(assets, liabilities), with
    (a0, a1) = delta and (perps, usd) = the range inventory at the pool price (0 for takers):
    - netExposure = |a0 + perps| $`\cdot`$ mark
    - perpDebt = max(-a0, 0) $`\cdot`$ mark
    - assets = perps $`\cdot`$ mark + usd + max(a0, 0) $`\cdot`$ mark + max(a1, 0)
    - liabilities = max(-a0, 0) $`\cdot`$ mark + max(-a1, 0)

28. $`\sum`$ active positions' preview equity $`\le`$ totalMargin + badDebt + 1 USDC atom.

29. FundingState equals the sum of active positions' raw perp balances (times $2^{96}$), maker inventory, and maker
    liquidity.

30. Settled + pending utilization charges reconcile with maker claim deltas and realized + pending reserve claims. A
    dedicated `touch()` and post-touch checkpoints isolate utilization from historical earnings and swap fees. Flooring
    may only leave charges above claims; claims may exceed charges only by one checkpoint-carry atom per observed maker
    interval.

31. Utilization reward routing:
    - a maker whose band-clipped X64 contribution is zero earns exactly zero from that side; the
      `probeUtilizationRouting` handler commits long-only and short-only intervals against unchanged maker geometry, so
      simultaneous market accrual cannot borrow the opposite side's tolerance; zero-contribution checks have no
      tolerance
    - a positive contributor may fall below its X64 capacity-weighted share by at most `4 * activeMakerCount + 3` atoms
      per side from segment and final-claim floors; it may exceed the sum of separately floored side shares by at most
      one atom per contributing side, including checkpoint carry
    - comparing each maker independently detects misrouting between eligible makers even when total rewards conserve

32. `claimSurplus` transfers exactly the surplus to its recipient, preserves accounting and controller state, and
    reverts with `NoSurplus` when none exists.
