// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerpManager} from "../IPerpManager.sol";

/// @title IMarginRatios
/// @notice Interface that a margin ratios module must implement to be usable by the PerpManager
interface IMarginRatios {
    /* STRUCTS */

    /// @param min The minimum margin ratio
    /// @param max The maximum margin ratio
    /// @param liq The margin ratio at which the position is liquidatable
    struct MarginRatios {
        uint24 min;
        uint24 max;
        uint24 liq;
    }

    /* FUNCTIONS */

    /// @notice Returns the margin ratios checked against for maker or taker positions given a perp config
    /// @dev All margin ratios are scaled by 1e6
    /// @param perp The configuration for the perp
    /// @param isMaker Whether the position is a maker. If false, the position is a taker
    /// @return marginRatios The margin ratios for the position
    function marginRatios(IPerpManager.PerpConfig calldata perp, bool isMaker) external returns (MarginRatios memory);
}
