// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IMarginRatios} from "../../src/interfaces/modules/IMarginRatios.sol";

/// @title MarginRatios
/// @notice A basic implementation of a margin ratios module.
contract MarginRatios is IMarginRatios {
    /// @inheritdoc IMarginRatios
    /// @dev Equivalent to 100%, or 1x leverage.
    uint24 public constant makerInitRatio = 1e6;
    /// @inheritdoc IMarginRatios
    /// @dev Equivalent to 90%, or ~1.11x leverage.
    uint24 public constant makerLiqRatio = 0.9e6;
    /// @inheritdoc IMarginRatios
    uint24 public constant makerBackstopRatio = 0.8e6;

    /// @inheritdoc IMarginRatios
    /// @dev Equivalent to 10%, or 10x leverage.
    uint24 public constant takerInitRatio = 0.1e6;
    /// @inheritdoc IMarginRatios
    /// @dev Equivalent to 5%, or 20x leverage.
    uint24 public constant takerLiqRatio = 0.05e6;
    /// @inheritdoc IMarginRatios
    uint24 public constant takerBackstopRatio = 0.02e6;

    /// @inheritdoc IMarginRatios
    function makerMarginRatios() external pure returns (uint24, uint24, uint24) {
        return (makerInitRatio, makerLiqRatio, makerBackstopRatio);
    }

    /// @inheritdoc IMarginRatios
    function takerMarginRatios() external pure returns (uint24, uint24, uint24) {
        return (takerInitRatio, takerLiqRatio, takerBackstopRatio);
    }
}
