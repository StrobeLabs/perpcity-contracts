# L-13

'Name: Long swaps undercharge LP fees due to floor-vs-ceil replay rounding
*Criticality: Low
Category: Rounding
Researcher: Helix

#### **Description**

For one-for-zero exact-output swaps, V4 rounds each segment's token1 input up, while PerpTickLogic reconstructs the same segment's quote volume with a floor-rounded liquidity amount. Consequently the LP-fee base can be lower than the quote actually debited by PoolManager, reducing both lpFeeAmt charged to the taker and fee growth credited to makers.

Impact: Long takers retain dust LP fees and makers receive correspondingly less. The passing PoC shows a 12-atom quote-volume mismatch and 3-atom LP-fee shortfall over 12 opens at an amplifying 50% LP fee. The discrepancy can accumulate but is economically negligible per trade, supporting Low severity.

#### **Recommendation**

Match V4's direction-specific amount1 rounding when replaying each segment, or reconcile the replayed segment volumes to the authoritative executed quote delta while preserving range attribution.