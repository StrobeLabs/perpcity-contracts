// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerpManager} from "../../interfaces/IPerpManager.sol";
import {ILockupPeriod} from "../../interfaces/modules/ILockupPeriod.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";

import {Initializable} from "@solady/src/utils/Initializable.sol";
import {UUPSUpgradeable} from "@solady/src/utils/UUPSUpgradeable.sol";

/// @title Lockup
/// @notice A basic implementation of an upgradeable lockup period module
contract Lockup is ILockupPeriod, UUPSUpgradeable, Initializable, Ownable {
    /* CONSTANTS */

    /// @notice The lockup period for new maker positions
    uint32 public constant LOCKUP_PERIOD = 7 days;

    /* CONSTRUCTOR */

    /// @dev Locks the implementation contract.
    constructor() {
        _disableInitializers();
    }

    /* INITIALIZER */

    /// @notice Initializes the proxy state.
    /// @param owner_ Owner who can authorize upgrades.
    function initialize(address owner_) external initializer {
        _initializeOwner(owner_);
    }

    /* FUNCTIONS */

    /// @inheritdoc UUPSUpgradeable
    function _authorizeUpgrade(address) internal override onlyOwner {}

    /// @inheritdoc ILockupPeriod
    function lockupPeriod(IPerpManager.PerpConfig calldata) external pure returns (uint32) {
        return LOCKUP_PERIOD;
    }
}
