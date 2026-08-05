# M-14

'Name: Unnecessary Maker Position Close DoS
*Criticality: Medium
Category: DoS
Location: https://github.com/GuardianOrg/perpcity-contracts-team1-1779718822807/blob/4bbe554fa5f5a1aed26190c9f1374f2f3b65655c/src/libraries/PerpLogic.sol#L209
Researcher: Cosine

**Description**
When a maker removes all liquidity, `adjustMaker()` first settles accrued maker funding/utilization fees directly against pos.margin:

`pos.margin = (pos.margin.toInt256() + p.marginDelta + lpFees.toInt256() - timeFees.total).toUint256().toUint128();`

If accrued funding owed by the maker exceeds the position’s settled margin, this conversion to uint256 reverts unless the maker supplies additional margin in the same call. Later, in the full close/conversion branch, the protocol only nets `pos.margin + pos.delta.amount1()` before converting residual perp exposure into a taker position. Residual perp PnL is not usable to cover the funding debt during the maker close step.

As a result, a maker position can be blocked from closing when its cash margin is insufficient, even though the remaining perp exposure could potentially be converted to a taker position and closed immediately to settle the debt. The maker may be forced to acquire and deposit extra USDC only to unblock the close, paying external swap/bridge/transaction costs and taking on extra operational friction.

**Recommendation**
Consider to allow full maker exits to account for the complete close-equity path instead of requiring nonnegative settled margin before conversion.

One approach is to support an atomic “remove maker liquidity and close residual taker exposure” flow, where funding debt, residual USD balance, residual perp close proceeds, and swap fees are netted before enforcing final nonnegative equity.