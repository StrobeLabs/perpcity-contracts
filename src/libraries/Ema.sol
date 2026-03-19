// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {WAD} from "./Constants.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";

/// @title Ema
/// @notice Library for computing exponential moving averages with continuous decay.
/// @dev Uses the formula: E_new = E_old * alpha + spot * (1 - alpha), where alpha = e^(-dt/tau).
/// After tau seconds with no updates, the old value is weighted ~36.8% (e^-1).
library Ema {
    using FixedPointMathLib for *;
    using SafeCastLib for *;

    /// @notice State that must be stored by contracts using this library.
    /// @param lastSpotX96 The last spot value (X96 scaled).
    /// @param lastEmaX96 The last computed EMA value (X96 scaled).
    /// @param lastUpdateTime Timestamp of the last update.
    struct State {
        uint256 lastSpotX96;
        uint256 lastEmaX96;
        uint32 lastUpdateTime;
    }

    /// @notice Initializes the EMA state with a starting value.
    /// @param state The EMA state to initialize.
    /// @param spotX96 The initial spot value (X96 scaled).
    /// @param timestamp The initialization timestamp.
    function initialize(State storage state, uint256 spotX96, uint32 timestamp) internal {
        state.lastSpotX96 = spotX96;
        state.lastEmaX96 = spotX96;
        state.lastUpdateTime = timestamp;
    }

    /// @notice Updates the EMA state with a new spot value.
    /// @param state The EMA state to update.
    /// @param spotX96 The new spot value (X96 scaled).
    /// @param timestamp The current timestamp.
    /// @param tau The time constant in seconds (e.g., 3600 for 1 hour).
    function update(State storage state, uint256 spotX96, uint32 timestamp, uint32 tau) internal {
        uint256 newEmaX96 = calcEma(state.lastEmaX96, spotX96, timestamp - state.lastUpdateTime, tau);
        state.lastSpotX96 = spotX96;
        state.lastEmaX96 = newEmaX96;
        state.lastUpdateTime = timestamp;
    }

    /// @notice Calculates the current EMA value without modifying state (view function).
    /// @param state The EMA state to read from.
    /// @param spotX96 The current spot value (X96 scaled).
    /// @param timestamp The current timestamp.
    /// @param tau The time constant in seconds.
    /// @return emaX96 The current EMA value (X96 scaled).
    function current(State storage state, uint256 spotX96, uint32 timestamp, uint32 tau)
        internal
        view
        returns (uint256 emaX96)
    {
        return calcEma(state.lastEmaX96, spotX96, timestamp - state.lastUpdateTime, tau);
    }

    /// @notice Pure EMA calculation.
    /// @dev Computes: E_old * e^(-dt/tau) + spot * (1 - e^(-dt/tau))
    /// @param lastEmaX96 The previous EMA value (X96 scaled).
    /// @param spotX96 The current spot value (X96 scaled).
    /// @param dt The time elapsed since the last update in seconds.
    /// @param tau The time constant in seconds.
    /// @return newEmaX96 The new EMA value (X96 scaled).
    function calcEma(uint256 lastEmaX96, uint256 spotX96, uint256 dt, uint32 tau)
        internal
        pure
        returns (uint256 newEmaX96)
    {
        // If no time has passed, return the last EMA (no change)
        if (dt == 0) return lastEmaX96;

        // Calculate alpha = e^(-dt/tau) as a WAD-scaled value
        // expWad expects input in WAD scale, so we compute: -dt * WAD / tau
        // Note: expWad handles negative inputs correctly
        int256 exponent = -int256(dt * WAD / tau);
        uint256 alphaWad = uint256(FixedPointMathLib.expWad(exponent));

        // E_new = E_old * alpha + spot * (1 - alpha)
        // Using WAD arithmetic: result = (lastEma * alpha + spot * (WAD - alpha)) / WAD
        // But since we're working with X96 scaled values, we need to be careful with precision
        newEmaX96 = (lastEmaX96 * alphaWad + spotX96 * (WAD - alphaWad)) / WAD;
    }
}
