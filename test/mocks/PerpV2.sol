// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Perp} from "src/Perp.sol";

/// @dev Upgrade target with an appended storage field and a migration meant to run atomically with the upgrade.
contract PerpV2 is Perp {
    uint256 public migrationValue;

    error MigrationFailed();

    /// @notice Sets the appended field; runs once, as the owner's atomic upgrade call.
    function initializeV2(uint256 value) external reinitializer(2) onlyOwner {
        migrationValue = value;
    }

    /// @notice A migration that touches market storage before rejecting a zero value.
    function initializeV2WithValidation(uint256 value) external reinitializer(2) onlyOwner {
        _s.tvlCap = 0;
        migrationValue = value;
        if (value == 0) revert MigrationFailed();
    }
}

/// @dev Reports a UUID other than the ERC-1967 implementation slot.
contract WrongUUIDImplementation {
    function proxiableUUID() external pure returns (bytes32) {
        return bytes32(uint256(1));
    }
}
