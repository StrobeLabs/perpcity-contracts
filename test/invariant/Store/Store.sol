// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

contract Store {
    uint256[] internal _activePositions;
    mapping(uint256 => uint256) internal _activeIndex;
    mapping(uint256 => bool) internal _isActive;

    uint256[] internal _closedPositions;
    /// @dev Handler-intended owner per active position: the requested holder at open, the recipient after a
    /// successful backstop. Cleared when the position fully exits.
    mapping(uint256 => address) public expectedOwner;

    uint256 public totalUsdcIn;
    /// @dev USDC paid out, measured from recipient wallet balances.
    uint256 public totalUsdcOut;
    /// @dev Set when a surplus claim violates its payout or accounting checks.
    bool public claimSurplusMismatch;
    uint256 public openCallCount;
    uint256 public releaseCallCount;
    uint256 public reduceCallCount;
    /// @dev Successful pool swaps (taker opens, closes, liquidations); scales the physical-capacity
    /// reconciliation tolerance, since each swap can leave bounded pool-rounding dust in the ledger.
    uint256 public swapCount;
    /// @dev Sum of the final quote legs of fully closed positions: the trading result each close settled into
    /// margin. Closes delete the position, so nothing else remembers it.
    int256 public realizedQuote;
    /// @dev Sum of quote-leg changes with no pool delta behind them: the negative-margin fold a maker
    /// liquidation makes on conversion. Subtracted so fee debt is never counted as trading PnL.
    int256 public nonPoolQuote;
    /// @dev Price-impact band checks scored on accepted taker swaps (see HandlerBase._settleBandCheck). A violation
    /// means an accepted swap left the amm outside the mark band or moved it away from the mark.
    uint256 public bandChecks;
    uint256 public bandViolations;
    /// @dev Funding the write paths settled into position margin, summed over every settlement; positive is
    /// charged to a position, negative credited. The count scales the rounding allowance.
    int256 public settledFunding;
    uint256 public fundingSettlementCount;
    /// @dev Total variation of the market's funding accumulator, observed after every handler call.
    uint256 public fundingTravelX96;
    int256 internal _lastFundingX96;

    /// @dev Bad-debt conservation ghosts derived from nominal actions and pre/post market state.
    uint256 public cumlRealizedDeficits;
    uint256 public cumlInsuranceConsumed;
    uint256 public cumlBadDebtRepaid;
    uint256 public cumlInsuranceIn;
    /// @dev Maker pending-claim checkpoints isolate utilization from other LP fees.
    mapping(uint256 => uint256) public makerUtilClaimCheckpoint;
    uint256 public makerUtilClaimed;
    uint256 public makerUtilFloorAllowance;
    uint256 public makerUtilCarryAllowance;
    uint256 public makerUtilAllocationViolations;
    uint256 public longUtilExclusionChecks;
    uint256 public shortUtilExclusionChecks;
    uint256 public longUtilExclusionViolations;
    uint256 public shortUtilExclusionViolations;
    uint256 public utilizationObservationFailures;
    uint256 public reserveUtilRealized;
    uint256 public takerUtilSettled;
    uint256 public utilizationAccrualCount;
    uint256 public utilizationSettlementCount;

    function recordUtilizationAccrual() external {
        utilizationAccrualCount++;
    }

    function recordMakerUtilization(
        uint256 claim,
        uint256 floorAllowance,
        bool checkLongExclusion,
        bool longExclusionViolated,
        bool checkShortExclusion,
        bool shortExclusionViolated,
        bool allocationViolated
    )
        external
    {
        makerUtilClaimed += claim;
        makerUtilFloorAllowance += floorAllowance;
        if (floorAllowance != 0) makerUtilCarryAllowance++;
        if (allocationViolated) makerUtilAllocationViolations++;
        if (checkLongExclusion) {
            longUtilExclusionChecks++;
            if (longExclusionViolated) longUtilExclusionViolations++;
        }
        if (checkShortExclusion) {
            shortUtilExclusionChecks++;
            if (shortExclusionViolated) shortUtilExclusionViolations++;
        }
    }

    function setMakerUtilClaimCheckpoint(uint256 posId, uint256 claim) external {
        makerUtilClaimCheckpoint[posId] = claim;
    }

    function recordUtilizationObservationFailure() external {
        utilizationObservationFailures++;
    }

    function recordReserveUtilization(uint256 amount) external {
        reserveUtilRealized += amount;
    }

    function recordTakerUtilization(uint256 amount) external {
        takerUtilSettled += amount;
        utilizationSettlementCount++;
    }

    function addPosition(uint256 posId) external {
        if (_isActive[posId]) return;
        _activeIndex[posId] = _activePositions.length;
        _activePositions.push(posId);
        _isActive[posId] = true;
    }

    /// @dev Records a full exit: the position leaves the active set, joins the closed set, and its expected
    /// owner is cleared.
    function closePosition(uint256 posId) external {
        if (!_isActive[posId]) return;
        _remove(posId);
        _closedPositions.push(posId);
        expectedOwner[posId] = address(0);
    }

    function setExpectedOwner(uint256 posId, address posOwner) external {
        expectedOwner[posId] = posOwner;
    }

    function closedPositions() external view returns (uint256[] memory) {
        return _closedPositions;
    }

    function _remove(uint256 posId) internal {
        if (!_isActive[posId]) return;
        uint256 idx = _activeIndex[posId];
        uint256 last = _activePositions[_activePositions.length - 1];
        _activePositions[idx] = last;
        _activeIndex[last] = idx;
        _activePositions.pop();
        delete _activeIndex[posId];
        _isActive[posId] = false;
    }

    function activePositions() external view returns (uint256[] memory) {
        return _activePositions;
    }

    function recordRealization(uint256 realized, uint256 consumed) external {
        cumlRealizedDeficits += realized;
        cumlInsuranceConsumed += consumed;
    }

    function addRepaid(uint256 repaid) external {
        cumlBadDebtRepaid += repaid;
    }

    function addInsuranceIn(uint256 amount) external {
        cumlInsuranceIn += amount;
    }

    function pickPosition(uint256 seed) external view returns (uint256, bool) {
        if (_activePositions.length == 0) return (0, false);
        return (_activePositions[seed % _activePositions.length], true);
    }

    function recordUsdcIn(uint256 amount) external {
        totalUsdcIn += amount;
    }

    function recordUsdcOut(uint256 amount) external {
        totalUsdcOut += amount;
    }

    function markClaimSurplusMismatch() external {
        claimSurplusMismatch = true;
    }

    function bumpOpen() external {
        openCallCount++;
    }

    function bumpRelease() external {
        releaseCallCount++;
    }

    function bumpReduce() external {
        reduceCallCount++;
    }

    function bumpSwap() external {
        swapCount++;
    }

    function addRealizedQuote(int256 amount) external {
        realizedQuote += amount;
    }

    function addNonPoolQuote(int256 amount) external {
        nonPoolQuote += amount;
    }

    function recordBandCheck(bool respected) external {
        bandChecks++;
        if (!respected) bandViolations++;
    }

    function recordSettledFunding(int256 amount) external {
        settledFunding += amount;
        fundingSettlementCount++;
    }

    function observeFunding(int256 fundingX96) external {
        int256 moved = fundingX96 - _lastFundingX96;
        fundingTravelX96 += moved < 0 ? uint256(-moved) : uint256(moved);
        _lastFundingX96 = fundingX96;
    }
}
