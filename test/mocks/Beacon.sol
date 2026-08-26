// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";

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
    uint256 public rawIndex;
    uint256 public updatedAt;
    bool public fail;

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

contract NoIndexBeacon {
    function somethingElse() external pure {}
}

contract ToggleBeacon is IBeacon {
    uint256 public raw;
    bool public fail;

    constructor(uint256 index_) {
        raw = index_;
    }

    function setRaw(uint256 index_) external {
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
