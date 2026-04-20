// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Modules} from "../libraries/SharedStructs.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";

/// @title IPerpFactory
/// @notice Interface for the PerpFactory contract.
interface IPerpFactory {
    event PerpCreated(
        address perp, PoolId poolId, Modules modules, uint256 initialIndex, uint24 emaWindow, uint256 protocolFee
    );

    error NotPoolManager();
    error StartingPriceTooLow();
    error StartingPriceTooHigh();
    error EmaWindowTooLow();
}
