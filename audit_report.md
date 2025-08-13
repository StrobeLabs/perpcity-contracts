# Security Audit Report: Perp City Perpetual Futures Protocol

## Executive Summary

This audit report identifies critical vulnerabilities in the Perp City perpetual futures protocol built on Uniswap v4. The protocol implements isolated margin perps with configurable features, using Uniswap v4 hooks for integration. Several high and critical severity issues have been identified that could lead to significant financial losses.

## Audit Scope

- **Repository**: perpcity-contracts
- **Commit**: Not specified
- **Files Audited**: All Solidity contracts in `/src` directory
- **Audit Focus**: Security vulnerabilities, Uniswap v4 integration risks, oracle manipulation, liquidation logic, and access control

## Severity Classification

- **Critical**: Direct risk of fund loss or protocol insolvency
- **High**: Significant risk requiring immediate attention
- **Medium**: Potential for exploitation under specific conditions
- **Low**: Best practice violations or minor issues

## Critical Findings

### 1. Missing Reentrancy Protection in Critical Functions

**Severity**: Critical  
**Location**: `PerpManager.sol`, `MakerActions.sol`, `TakerActions.sol`

The protocol lacks reentrancy guards on functions that perform external calls and state changes:

- `closeMakerPosition()` and `closeTakerPosition()` transfer USDC after state changes
- `settleExcess()` in `MakerActions.sol:215-280` creates new taker positions during maker position closure
- Hook functions can be re-entered through malicious tokens or callbacks

**Impact**: Attackers could drain funds through reentrancy attacks similar to the Uniswap Universal Router vulnerability mentioned in the audit preparation document.

**Recommendation**: 
- Add `ReentrancyGuard` to all external functions that modify state
- Follow checks-effects-interactions pattern strictly
- Consider using OpenZeppelin's `ReentrancyGuard`

### 2. Unrestricted Access to beforeSwapReturnDelta Hook

**Severity**: Critical  
**Location**: `PerpManager.sol:189`, `Hook.sol:163-209`

The hook permissions include `beforeSwapReturnDelta: true` but the function is not implemented:

```solidity
beforeSwapReturnDelta: true,  // Line 189
```

**Impact**: This could allow unauthorized manipulation of swap deltas if the hook is called incorrectly.

**Recommendation**: Either implement the function properly or set the permission to false.

### 3. Centralized Oracle with No Validation

**Severity**: Critical  
**Location**: `TestnetBeacon.sol:38-47`, `PerpLogic.sol:175`

The oracle is completely centralized with a single owner able to update prices:

```solidity
function updateData(bytes calldata proof, bytes calldata publicSignals) external onlyOwner {
    data = abi.decode(publicSignals, (uint256));
```

No validation is performed on price updates, allowing arbitrary price manipulation.

**Impact**: Oracle owner can manipulate prices to trigger mass liquidations or extract value.

**Recommendation**: 
- Implement price bounds checking
- Add multiple oracle sources
- Use Chainlink or other decentralized oracles for production
- Add circuit breakers for extreme price movements

## High Severity Findings

### 4. Insufficient TWAP Window Protection

**Severity**: High  
**Location**: `PerpLogic.sol:171-178`, `SharedPositionLogic.sol:144`

The TWAP calculation uses a configurable window but lacks protection against manipulation:

```solidity
uint32 twapSecondsAgo = (block.timestamp - perp.creationTimestamp).toUint32();
twapSecondsAgo = twapSecondsAgo > perp.twapWindow ? perp.twapWindow : twapSecondsAgo;
```

**Impact**: In early stages of a perp market, the TWAP window is very short, making price manipulation easier.

**Recommendation**: 
- Enforce minimum TWAP windows (e.g., 15 minutes)
- Increase TWAP window requirements for low liquidity pools
- Consider using multiple time windows for validation

### 5. MarketDeath Position Closure Order Vulnerability

**Severity**: High  
**Location**: `MarketDeath.sol:78-107`

Positions are closed from newest to oldest, creating unfair advantages:

```solidity
uint128 currentPosId = perp.nextTakerPosId - 1; // Starts from newest
```

**Impact**: 
- Early traders are penalized while late entrants may escape losses
- Creates incentive for sybil attacks to open many small positions late

**Recommendation**: Consider random or pro-rata closure order, or close largest positions first.

### 6. Vault Unlimited Approval Pattern

**Severity**: High  
**Location**: `PerpVault.sol:9`

```solidity
SafeTransferLib.safeApprove(usdc, perpManager, type(uint256).max);
```

**Impact**: If PerpManager is compromised, all vault funds can be drained.

**Recommendation**: Implement pull pattern with specific approval amounts per operation.

### 7. settleExcess Creates Leveraged Positions Without User Consent

**Severity**: High  
**Location**: `MakerActions.sol:265-279`

When closing maker positions with excess perps that cannot be swapped, the protocol automatically creates leveraged taker positions:

```solidity
uint256 margin = notional.mulDiv(FixedPoint96.UINT_Q96, perp.maxOpeningLevX96).scale18To6();
perp.takerPositions[takerPosId] = IPerpManager.TakerPos({
    holder: holder,
    isLong: isExcessLong,
    size: absExcessPerps,
    margin: margin.toUint128(),
    entryValue: 0,
```

**Impact**: Users unexpectedly hold leveraged positions they didn't intend to open, with maximum leverage.

**Recommendation**: 
- Allow users to specify if they accept auto-created positions
- Provide alternative settlement mechanisms
- Consider partial liquidation instead

## Medium Severity Findings

### 8. No Slippage Protection in Liquidations

**Severity**: Medium  
**Location**: `MarketDeath.sol:81-87`, `TakerActions.sol:129,136`

Liquidation parameters use maximum values without slippage protection:

```solidity
minAmt0Out: 0,
minAmt1Out: 0,
maxAmt1In: type(uint128).max,
```

**Impact**: Liquidations can be sandwiched, causing additional losses.

**Recommendation**: Calculate reasonable slippage bounds based on current prices.

### 9. Bad Debt Accumulation Without Recovery

**Severity**: Medium  
**Location**: `SharedPositionLogic.sol:118`

```solidity
perp.badDebt += uint128(uint256(-netMargin).scale18To6());
```

**Impact**: No mechanism exists to recover bad debt, leading to permanent protocol insolvency.

**Recommendation**: Implement insurance fund or socialized loss mechanisms.

### 10. Price Impact Band Can Be Bypassed

**Severity**: Medium  
**Location**: `SharedPositionLogic.sol:154-156`

Price impact is only checked after position changes, not during:

```solidity
if (priceX96 < minPriceX96 || priceX96 > maxPriceX96) {
    revert IPerpManager.PriceImpactTooHigh(priceX96, minPriceX96, maxPriceX96);
}
```

**Impact**: Large positions can manipulate prices if broken into multiple transactions.

**Recommendation**: Check cumulative price impact over time window.

### 11. Funding Rate Calculation Precision Loss

**Severity**: Medium  
**Location**: `PerpLogic.sol:177`

```solidity
perp.premiumPerSecondX96 = ((int256(markTwapX96) - int256(indexTwapX96)) / perp.fundingInterval.toInt256());
```

**Impact**: Integer division causes precision loss in funding calculations.

**Recommendation**: Multiply before division to maintain precision.

### 12. Hook validateCaller Modifier Insufficient

**Severity**: Medium  
**Location**: `Hook.sol:39-49`

The modifier only checks if sender is router/posm but doesn't verify the actual transaction initiator:

```solidity
if (hookSender != address(c.router) && hookSender != address(c.posm)) {
    revert IPerpManager.InvalidPeriphery(hookSender, address(c.router), address(c.posm));
}
```

**Impact**: Could allow unauthorized access if router/posm is compromised.

**Recommendation**: Implement additional context validation.

## Low Severity Findings

### 13. Missing Event Emissions

**Location**: Multiple functions lack events for state changes
- `updateTwPremiums()` 
- `updatePremiumPerSecond()`
- Bad debt accumulation

**Recommendation**: Emit events for all significant state changes.

### 14. Insufficient Input Validation

**Location**: `PerpLogic.sol:90-110`
- No validation for `twapWindow` minimum
- No validation for `fundingInterval` bounds
- `makerLockupPeriod` can be set to extreme values

**Recommendation**: Add reasonable bounds for all parameters.

### 15. Floating Pragma

**Location**: All contracts use `^0.8.26`

**Recommendation**: Lock to specific compiler version for production.

## Recommendations

### Immediate Actions Required:
1. Implement reentrancy guards on all external functions
2. Fix hook permissions and implementation
3. Decentralize oracle system with validation
4. Add minimum TWAP windows
5. Implement proper slippage protection

### Architecture Improvements:
1. Consider implementing partial liquidations
2. Add insurance fund mechanism
3. Implement circuit breakers for extreme market conditions
4. Add timelocks for parameter updates
5. Consider using CREATE2 for deterministic vault addresses

### Testing Recommendations:
1. Extensive fuzzing of math libraries
2. Flash loan attack simulations
3. Oracle manipulation scenarios
4. Gas griefing tests
5. Multi-block MEV attack simulations

## Conclusion

The protocol contains several critical vulnerabilities that must be addressed before mainnet deployment. The lack of reentrancy protection, centralized oracle, and various precision/validation issues pose significant risks. The integration with Uniswap v4 hooks requires careful attention to access control and state management.

Given the sensitivity of handling tens of millions of dollars, we strongly recommend:
1. Addressing all critical and high severity issues
2. Comprehensive testing including formal verification
3. Multiple independent audits
4. Gradual rollout with strict position limits
5. Bug bounty program before full launch

The innovative use of Uniswap v4 hooks shows promise, but the current implementation requires significant security hardening before it can be considered production-ready.