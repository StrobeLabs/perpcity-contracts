// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";
import {IPerp} from "src/interfaces/IPerp.sol";

/// @dev A live pool observation that changes when a composed action executes its first swap.
contract PoolPriceBeacon is IBeacon {
    IPerp internal immutable market;

    constructor(IPerp market_) {
        market = market_;
    }

    function index() external view returns (uint256 price, uint256 updatedAt) {
        (,, price,) = market.poolState();
        return (price, block.timestamp);
    }

    function twAvg(uint32) external view returns (uint256 price) {
        (,, price,) = market.poolState();
    }

    function increaseCardinalityCap(uint16) external pure {}
}

contract FixedBeacon is IBeacon {
    uint256 internal _index;

    constructor(uint256 index_) {
        _index = index_;
    }

    function setIndex(uint256 index_) external {
        _index = index_;
    }

    function index() external view returns (uint256, uint256) {
        return (_index, block.timestamp);
    }

    function twAvg(uint32) external view returns (uint256) {
        return _index;
    }

    function increaseCardinalityCap(uint16) external pure {}
}

contract RevertingBeacon is IBeacon {
    function index() external pure returns (uint256, uint256) {
        revert();
    }

    function twAvg(uint32) external pure returns (uint256) {
        revert();
    }

    function increaseCardinalityCap(uint16) external pure {}
}

contract ConfigurableBeacon is IBeacon {
    uint256 internal rawIndex;
    uint256 internal updatedAt;
    bool internal fail;

    constructor(uint256 index_, uint256 updatedAt_) {
        rawIndex = index_;
        updatedAt = updatedAt_;
    }

    function set(uint256 rawIndex_, uint256 updatedAt_) external {
        rawIndex = rawIndex_;
        updatedAt = updatedAt_;
        fail = false;
    }

    function setFail(bool fail_) external {
        fail = fail_;
    }

    function index() external view returns (uint256, uint256) {
        if (fail) revert();
        return (rawIndex, updatedAt);
    }

    function twAvg(uint32) external view returns (uint256) {
        return rawIndex;
    }

    function increaseCardinalityCap(uint16) external pure {}
}

contract NoIndexBeacon {}

contract ToggleBeacon is IBeacon {
    uint256 internal raw;
    bool internal fail;

    constructor(uint256 index_) {
        raw = index_;
    }

    function setFail(bool fail_) external {
        fail = fail_;
    }

    function index() external view returns (uint256, uint256) {
        if (fail) revert();
        return (raw, block.timestamp);
    }

    function twAvg(uint32) external view returns (uint256) {
        return raw;
    }

    function increaseCardinalityCap(uint16) external pure {}
}
