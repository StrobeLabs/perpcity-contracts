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
    uint256 public openCallCount;
    uint256 public closeCallCount;
    uint256 public liquidateCallCount;
    uint256 public releaseCallCount;
    uint256 public reduceCallCount;
    /// @dev Successful pool swaps (taker opens, closes, liquidations); scales the physical-capacity
    /// reconciliation tolerance, since each swap can leave bounded pool-rounding dust in the ledger.
    uint256 public swapCount;
    /// @dev Funding the write paths settled into position margin, summed over every settlement. Positive is
    /// charged to a position, negative is credited.
    int256 public settledFunding;
    uint256 public fundingSettlementCount;
    /// @dev Total variation of the market's funding accumulator observed after each handler call.
    uint256 public fundingIndexTravelX96;
    int256 internal _lastFundingX96;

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

    function pickPosition(uint256 seed) external view returns (uint256, bool) {
        if (_activePositions.length == 0) return (0, false);
        return (_activePositions[seed % _activePositions.length], true);
    }

    function recordUsdcIn(uint256 amount) external {
        totalUsdcIn += amount;
    }

    function bumpOpen() external {
        openCallCount++;
    }

    function bumpClose() external {
        closeCallCount++;
    }

    function bumpLiquidate() external {
        liquidateCallCount++;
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

    function recordSettledFunding(int256 amount) external {
        settledFunding += amount;
        fundingSettlementCount++;
    }

    function recordFundingIndex(int256 fundingX96) external {
        int256 moved = fundingX96 - _lastFundingX96;
        fundingIndexTravelX96 += moved < 0 ? uint256(-moved) : uint256(moved);
        _lastFundingX96 = fundingX96;
    }
}
