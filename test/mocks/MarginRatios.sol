// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IMarginRatios} from "../../src/interfaces/modules/IMarginRatios.sol";

/// @title MarginRatios
/// @notice A basic implementation of a margin ratios module.
contract MarginRatios is IMarginRatios {
    /// @notice The minimum margin ratio for maker positions, equivalent to 100% or 1x leverage
    uint24 public constant INITIAL_MAKER_RATIO = 1e6;
    /// @notice The margin ratio at which maker positions are liquidatable, equivalent to 90% or ~1.11x leverage
    uint24 public constant LIQUIDATION_MAKER_RATIO = 0.9e6; // 90% / 1.11x leverage
    /// @notice The margin ratio below which maker positions can be backstopped
    uint24 public constant BACKSTOP_MAKER_RATIO = 0.8e6;

    /// @notice The minimum margin ratio for taker positions, equivalent to 10% or 10x leverage
    uint24 public constant INITIAL_TAKER_RATIO = 0.1e6;
    /// @notice The margin ratio at which taker positions are liquidatable, equivalent to 5% or 20x leverage
    uint24 public constant LIQUIDATION_TAKER_RATIO = 0.05e6;
    /// @notice The margin ratio below which taker positions can be backstopped
    uint24 public constant BACKSTOP_TAKER_RATIO = 0.02e6;

    function makerMarginRatios() external pure returns (uint24, uint24, uint24) {
        return (INITIAL_MAKER_RATIO, LIQUIDATION_MAKER_RATIO, BACKSTOP_MAKER_RATIO);
    }

    function takerMarginRatios() external pure returns (uint24, uint24, uint24) {
        return (INITIAL_TAKER_RATIO, LIQUIDATION_TAKER_RATIO, BACKSTOP_TAKER_RATIO);
    }
}
