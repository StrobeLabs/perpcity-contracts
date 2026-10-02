# Accounting fixes for v0.2.2-upgradeable

Base: `5f069142bdd52c9da521de9792576197417db62c`. These changes are implemented directly against this branch; no commits are taken from `main`.

## Validated defects

Nine correctness assertions failed against the unchanged proxy-based target. Additional maker reward, voluntary conversion, and deposit-ordering cases were tested by reintroducing their defects individually.

| Defect | Evidence before the fix | Correction |
| --- | --- | --- |
| Premature maker-conversion debt | A maker with 52.547391 USDC of positive equity converted into 113.284990 of equity and 60.737599 of newly booked debt, with funding and liquidation fees disabled. | Preserve signed quote and perp inventory; move negative settled margin into quote debt. Book terminal debt only once residual exposure closes. |
| Gross withdrawal debit | A haircut remained in the contract while its entire gross claim was removed from total margin. | Debit only the actual USDC payout. |
| Gross fee debit | A swap repaying debt increased cash outside the recorded buckets. | Debit only the net fee-bucket credits; retain gross trader charges and gross fee event fields. Include incoming deposits before fee socialization. |
| Unchecked fee subtraction | A 2 USDC debit from 1 USDC total margin succeeded by wrapping. | Use checked subtraction after correcting net credits and deposit ordering. |
| Missing consumed-insurance credit | After covering a 20 USDC loss, 120 USDC held was represented by only 100 USDC in buckets. | Move covered insurance into total margin; book only uncovered losses as new debt. Emit the existing loss event for fully covered losses as well. |
| Missing debt-repaying donation credit | A 20 USDC donation retiring 20 USDC debt left the incoming cash unaccounted. | Credit the debt-repayment portion to total margin and the excess to insurance. |
| Incorrect haircut calculation | A 12 USDC claim against 100 margin and 20 debt received 9.60 rather than 10. A fully impaired claim at zero margin reverted. | Use `ceil(claim * debt / (margin + debt))`, capped at outstanding debt; permit zero-payout claims to retire debt. |
| Uncapped liquidation rewards | An insolvent taker reward consumed an additional 0.20 USDC of insurance. Maker rewards could add losses or make a partial liquidation revert. | Cap at post-action equity. Maker rewards also preserve the residual exposure's taker liquidation buffer; partial actions retain the nonnegative-margin constraint. |

## Accounting and compatibility

`totalMargin + insurance + creatorFees + protocolFees` represents cash held, excluding intentional direct USDC gifts. A haircut retires an impaired claim without removing the retained cash from this sum. Insurance coverage transfers cash between insurance and active collateral; it does not send USDC out of the market.

`badDebt <= totalMargin` is not an invariant. Genuine realized losses can exceed the remaining collateral. The fixes remove faulty accounting rather than imposing an arbitrary debt ceiling.

No storage fields, market entry points, event signatures, or `SwapResult` fields change. Net fee credits are carried separately inside the swap path. The stateless linked `PerpAccountingLogic` library handles cash settlement and maker reward calculations to keep `PerpLogic` within EIP-170. Deploying a new implementation requires linking this library as well as `PerpLogic`.

The initial proxy storage-layout snapshot remains the reference. The existing UUPS and upgrade-script tests exercise state preservation and subsequent settlement. The authority and deployment configuration are unchanged.

## Regression evidence

Regression owners are `AccountingTest` / `AccountingFuzzTest`, `ConversionAccountingTest`, `FeeAccountingTest`, and `RewardAccountingTest`. Existing conversion tests now check the preserved quote representation rather than require it to be cleared. A shared market fixture is reused by fee, reward, and surplus tests.

Twelve temporary mutations were rejected by the intended assertions: insurance credit, donation credit, haircut denominator, gross payout debit, gross fee debit, unchecked fee debit, taker reward cap, maker reward cap, premature conversion debt, voluntary conversion, opening-deposit ordering, and adjustment-deposit ordering. All temporary source changes were restored.

Coverage includes insurance exhaustion and full coverage, donation excess, debt repayment through fees, haircut rounding and capping, empty collateral, signed conversion and subsequent payout, partial/full rewards, event payloads, and cash/claim conservation. The stateful harness also requires exact equality between cash buckets and USDC balances; its actions do not generate direct gifts.

Validation completed with the CI profile: 185 unit tests, 52 fuzz tests (including 800,000-run defaults and explicitly bounded market flows), and 8 stateful invariants at 128 runs × 500 calls. Formatting, storage-layout compatibility, and size gates passed. `PerpLogic` runtime is 24,352 bytes (224 bytes below EIP-170); `PerpAccountingLogic` is 3,668 bytes.

Run the branch's existing partitions and compatibility gates:

```sh
FOUNDRY_PROFILE=ci forge test --no-match-contract '(Fuzz|Invariant)Test$'
FOUNDRY_PROFILE=ci forge test --match-contract 'FuzzTest$'
FOUNDRY_PROFILE=ci forge test --match-contract 'InvariantTest$'
forge fmt --check
forge build --sizes --skip 'test/**' --skip 'script/**'
python3 script/check-storage-layout.py script/storage-layout/Perp.json
```

## Limits

The fixes prevent future execution from reproducing these defects. They do not reconcile historical claims, funding checkpoints, corrupted tick state, or V4 inventory, and do not supply replacement storage values or broadcast an upgrade. Tick-boundary traversal and combined creator/protocol socialization are already corrected on the base and remain unchanged. Funding model and module configuration changes are outside this PR.
