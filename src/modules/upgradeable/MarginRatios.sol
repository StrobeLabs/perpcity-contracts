// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerpManager as Mgr} from "../../interfaces/IPerpManager.sol";
import {IMarginRatios} from "../../interfaces/modules/IMarginRatios.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";

import {Initializable} from "@solady/src/utils/Initializable.sol";
import {UUPSUpgradeable} from "@solady/src/utils/UUPSUpgradeable.sol";

/// @title MarginRatios
/// @notice A basic implementation of an upgradeable margin ratios module
contract MarginRatios is IMarginRatios, UUPSUpgradeable, Initializable, Ownable {
    /* CONSTANTS */

    /// @notice The minimum margin ratio for maker positions, equivalent to 90% or 1.11x leverage
    uint24 public constant MIN_MAKER_RATIO = 0.9e6;
    /// @notice The maximum margin ratio for maker positions, equivalent to 200% or 0.5x leverage
    uint24 public constant MAX_MAKER_RATIO = 2e6;
    /// @notice The margin ratio at which maker positions are liquidatable, equivalent to 50% or 2x leverage
    uint24 public constant LIQUIDATION_MAKER_RATIO = 0.5e6; // 50% / 2x leverage

    /// @notice The minimum margin ratio for taker positions, equivalent to 10% or 10x leverage
    uint24 public constant MIN_TAKER_RATIO = 0.1e6;
    /// @notice The maximum margin ratio for taker positions, equivalent to 200% or 0.5x leverage
    uint24 public constant MAX_TAKER_RATIO = 2e6;
    /// @notice The margin ratio at which taker positions are liquidatable, equivalent to 5% or 20x leverage
    uint24 public constant LIQUIDATION_TAKER_RATIO = 0.05e6;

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

    /// @inheritdoc IMarginRatios
    function marginRatios(Mgr.PerpConfig calldata, bool maker) external pure returns (MarginRatios memory) {
        if (maker) return MarginRatios({min: MIN_MAKER_RATIO, max: MAX_MAKER_RATIO, liq: LIQUIDATION_MAKER_RATIO});
        else return MarginRatios({min: MIN_TAKER_RATIO, max: MAX_TAKER_RATIO, liq: LIQUIDATION_TAKER_RATIO});
    }
}
