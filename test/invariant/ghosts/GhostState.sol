// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

contract GhostState {
    uint256[] internal _activePositions;
    mapping(uint256 => uint256) internal _activeIndex;
    mapping(uint256 => bool) internal _isActive;

    uint256[] internal _closedPositions;
    mapping(uint256 => bool) public isClosed;
    /// @dev Handler-intended owner per active position: the requested holder at open, the recipient after a
    /// successful backstop. Cleared when the position fully exits.
    mapping(uint256 => address) public expectedOwner;

    uint256 public totalMarginIn;
    uint256 public totalMarginOut;
    uint256 public openCallCount;
    uint256 public closeCallCount;
    uint256 public liquidateCallCount;
    uint256 public releaseCallCount;
    uint256 public reduceCallCount;
    uint256 public revertCount;
    /// @dev Successful pool swaps (taker opens, closes, liquidations); scales the physical-capacity
    /// reconciliation tolerance, since each swap can leave bounded pool-rounding dust in the ledger.
    uint256 public swapCount;

    int256 public lastFundingX96;
    bool public fundingHasBeenObserved;

    function addPosition(uint256 posId) external {
        if (_isActive[posId]) return;
        _activeIndex[posId] = _activePositions.length;
        _activePositions.push(posId);
        _isActive[posId] = true;
    }

    function removePosition(uint256 posId) external {
        _remove(posId);
    }

    /// @dev Records a full exit: the position leaves the active set, joins the closed set, and its expected
    /// owner is cleared.
    function closePosition(uint256 posId) external {
        if (!_isActive[posId]) return;
        _remove(posId);
        _closedPositions.push(posId);
        isClosed[posId] = true;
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

    function activeCount() external view returns (uint256) {
        return _activePositions.length;
    }

    function isActive(uint256 posId) external view returns (bool) {
        return _isActive[posId];
    }

    function pickPosition(uint256 seed) external view returns (uint256, bool) {
        if (_activePositions.length == 0) return (0, false);
        return (_activePositions[seed % _activePositions.length], true);
    }

    function recordMarginIn(uint256 amount) external {
        totalMarginIn += amount;
    }

    function recordMarginOut(uint256 amount) external {
        totalMarginOut += amount;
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

    function bumpRevert() external {
        revertCount++;
    }

    function bumpSwap() external {
        swapCount++;
    }

    function recordFunding(int256 cumlFundingX96) external {
        lastFundingX96 = cumlFundingX96;
        fundingHasBeenObserved = true;
    }
}
