// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerpManager} from "../interfaces/IPerpManager.sol";
import {IFees} from "../interfaces/modules/IFees.sol";
import {INTERVAL, POOL_MANAGER, SCALE_1E6, UINT_Q96} from "./Constants.sol";
import {UniV4Router as Router} from "./UniV4Router.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

/// @title UtilizationFee
/// @notice Library for calculating utilization fees
library UtilizationFee {
    using FixedPointMathLib for *;
    using SafeCastLib for *;

    /// @notice The state with trackers related to utilization fees accumulated and owed
    /// @param cumlUtilizationX96 The cumulative utilization fee per position size since market creation, scaled by 2^96
    /// @param utilFeePerSecX96 The utilization fee per second per position size owed to LPs, scaled by 2^96
    /// @param undonatedUtilFees The utilization fees that have not been sent to LPs yet
    /// @param lastCumlUtilUpdate The timestamp of the last update to cumlUtilizationX96
    struct State {
        uint256 cumlUtilizationX96;
        uint256 utilFeePerSecX96;
        uint128 undonatedUtilFees;
        uint32 lastCumlUtilUpdate;
    }

    /// @notice Updates cumlUtilizationX96 based on utilFeePerSecX96 and time since lastCumlUtilUpdate
    /// @dev This function should be called before an action is taken and updateUtilFeePerSec() is called
    /// @param state The utilization fee state to read and update
    /// @param key The key of the perp to query the current price for
    /// @param takerNotional The total notional value of open taker positions
    function updateCumlUtilization(State storage state, PoolKey calldata key, uint256 takerNotional) internal {
        uint256 timeSinceLastUpdate = block.timestamp - state.lastCumlUtilUpdate;
        state.lastCumlUtilUpdate = block.timestamp.toUint32();

        (uint160 sqrtPriceX96,,,) = StateLibrary.getSlot0(POOL_MANAGER, key.toId());
        uint256 priceX96 = sqrtPriceX96.fullMulDiv(sqrtPriceX96, UINT_Q96);

        // calculate the usd value of utilization fees owed for one position size since the last update
        // utilFeePerSec * seconds since last update * value of one position size
        uint256 utilFeeAmtPerPerpX96 = state.utilFeePerSecX96.fullMulDiv(timeSinceLastUpdate * priceX96, UINT_Q96);
        state.cumlUtilizationX96 += utilFeeAmtPerPerpX96;

        // add the usd value of utilization fees owed for all open taker positions to undonatedUtilFees
        // utilFeeAmtPerPerp * number of perps held by takers
        state.undonatedUtilFees += utilFeeAmtPerPerpX96.fullMulDiv(takerNotional, UINT_Q96).toUint128();
    }

    /// @notice Updates utilFeePerSecX96 based on the utilization fee per INTERVAL (1 day)
    /// @dev This function should be called after updateCumlUtilization() and an action is taken
    /// @param state The utilization fee state to read and update
    /// @param utilizationFee The utilization fee per second per position size owed to LPs
    function updateUtilFeePerSec(State storage state, uint24 utilizationFee) internal {
        // utilFeePerSec = util fee per day / seconds in a day
        state.utilFeePerSecX96 = utilizationFee.fullMulDiv(UINT_Q96, INTERVAL * SCALE_1E6);
    }

    /// @notice Calculates the utilization fee amount owed for a given position
    /// @param state The utilization fee state to read from
    /// @param pos The position to calculate the utilization fee for
    /// @return The utilization fee amount owed for the position
    function calcUtilFeeAmt(State storage state, IPerpManager.Position memory pos) internal view returns (uint256) {
        if (pos.makerDetails.liquidity > 0) return 0; // makers don't pay utilization fees

        // (delta cuml utilization per position size) * taker notional position size
        return (state.cumlUtilizationX96 - pos.entryCumlUtilizationX96).fullMulDiv(pos.entryPerpDelta.abs(), UINT_Q96);
    }

    /// @notice Donates the accumulated utilization fees to LPs
    /// @param state The utilization fee state to read and update
    /// @param key The key of the perp to donate the utilization fees for
    /// @param percent The percentage of the accumulated utilization fees to donate, scaled by 1e6
    /// @dev This function assumes percent <= 1e6
    function donateUtilizationFees(State storage state, PoolKey calldata key, uint24 percent) internal {
        uint256 amount = state.undonatedUtilFees.fullMulDiv(percent, SCALE_1E6);
        Router.executeAction(Router.DONATE, abi.encode(Router.DonateConfig(key, amount)));
        state.undonatedUtilFees -= amount.toUint128();
    }
}
