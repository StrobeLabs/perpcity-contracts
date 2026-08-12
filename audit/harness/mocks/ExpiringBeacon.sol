// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";

/// @title ExpiringBeacon
/// @notice A minimal IBeacon that additionally exposes freshness metadata via `updatedAt()`.
///
/// The production `IdentityBeacon` exposes only `index()` and no last-update timestamp (audit
/// rd2-I-01: "Oracle Reports Lack Expiry"), so a downstream consumer cannot tell a fresh reading
/// from an arbitrarily old one. This mock is the freshness-capable beacon that mechanism G's
/// `readIndex()` staleness seam is designed to gate: it records `block.timestamp` on every update
/// and returns it from `updatedAt()`. It lets the harness demonstrate that a report older than
/// `MAX_INDEX_AGE` is rejected once the freshness accessor exists.
contract ExpiringBeacon is IBeacon {
    uint256 private _index;
    uint256 private _updatedAt;

    constructor(uint256 initialIndex) {
        _index = initialIndex;
        _updatedAt = block.timestamp;
    }

    /// @inheritdoc IBeacon
    function index() external view returns (uint256) {
        return _index;
    }

    /// @notice Freshness metadata: the block timestamp of the most recent index write.
    function updatedAt() external view returns (uint256) {
        return _updatedAt;
    }

    /// @notice Publish a new index, stamping it fresh at the current block.
    function update(uint256 newIndex) external {
        _index = newIndex;
        _updatedAt = block.timestamp;
    }

    
    /// @dev Stale-extrapolating, exactly like IdentityBeacon: returns the last stored index, which is
    /// precisely why a TWAP read cannot itself reveal staleness.
    function twAvg(uint32) external view returns (uint256) {
        return _index;
    }

    
    function increaseCardinalityCap(uint16) external {}
}
