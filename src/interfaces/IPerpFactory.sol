// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Modules, WithdrawalConfig} from "../libraries/Structs.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";

/// @title IPerpFactory
/// @notice Interface for the PerpFactory contract.
interface IPerpFactory {
    /// @notice Emitted when a new perp is created.
    /// @param perp The address of the new perp.
    /// @param poolId The Uniswap V4 pool ID of the new perp.
    /// @param modules The initial set of modules for the new perp.
    /// @param initialIndex The initial index of the new perp.
    /// @param emaWindow The EMA window of the new perp.
    /// @param protocolFee The protocol fee of the new perp.
    /// @param sqrtPriceX96 The starting square root price of the new perp.
    /// @param tick The initial tick of the new perp.
    /// @param owner The initial owner of the new perp.
    event PerpCreated(
        address perp,
        PoolId poolId,
        Modules modules,
        uint256 initialIndex,
        uint24 emaWindow,
        uint256 protocolFee,
        uint160 sqrtPriceX96,
        int24 tick,
        address owner
    );

    /// @notice Thrown when callback is attempted by any caller other than the PoolManager contract.
    error NotPoolManager();
    /// @notice Thrown when the starting square root price is less than MIN_SQRT_PRICE_X96.
    error StartingPriceTooLow();
    /// @notice Thrown when the starting square root price is greater than MAX_SQRT_PRICE_X96.
    error StartingPriceTooHigh();
    /// @notice Thrown when the EMA window is 0.
    error EmaWindowTooLow();
    /// @notice Thrown when the withdrawal-controller implementation has no runtime code.
    error NotAContract();

    /// @notice Creates a new perp.
    /// @param owner The initial owner of the perp.
    /// @param governor The market's delayed authority: loosens withdrawal limits and rotates the controller.
    /// @param modules The initial set of modules for the perp.
    /// @param emaWindow The EMA window of the perp.
    /// @param salt A salt for unique deployment of the perp.
    /// @param withdrawalConfig The market's instant-withdrawal bucket and challenge window. There are no
    /// factory defaults; a zero challenge window is rejected, and a zero bucket queues every payout.
    /// @return perp The address of the new perp.
    function createPerp(
        address owner,
        address governor,
        Modules memory modules,
        uint24 emaWindow,
        bytes32 salt,
        WithdrawalConfig memory withdrawalConfig
    ) external returns (address perp);
}
