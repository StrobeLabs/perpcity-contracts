// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Perp} from "../../src/Perp.sol";

/// @dev Test upgrade with an appended storage field and an atomic migration.
contract PerpV2 is Perp {
    uint256 public migrationValue;

    function initializeV2(uint256 value) external reinitializer(2) onlyOwner {
        migrationValue = value;
    }
}

/// @dev Reject implementations exposing a non-ERC-1967 UUID.
contract WrongUUIDImplementation {
    function proxiableUUID() external pure returns (bytes32) {
        return bytes32(uint256(1));
    }
}
