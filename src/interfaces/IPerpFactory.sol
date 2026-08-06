// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Modules} from "../libraries/Structs.sol";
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

    /// @notice Emitted when the protocol-level controller roles are rotated.
    /// @param admin The new controller admin.
    /// @param guardian The new controller guardian.
    event ControllerRolesSet(address admin, address guardian);

    /// @notice Emitted when the default controller configuration for new markets changes.
    /// @param capacity Default bucket capacity.
    /// @param refillPerSecond Default bucket refill rate.
    /// @param challengeWindow Default challenge window.
    /// @param timelock Default controller admin timelock.
    event ControllerDefaultsSet(uint128 capacity, uint128 refillPerSecond, uint48 challengeWindow, uint256 timelock);

    /// @notice Thrown when callback is attempted by any caller other than the PoolManager contract.
    error NotPoolManager();
    /// @notice Thrown when the starting square root price is less than MIN_SQRT_PRICE_X96.
    error StartingPriceTooLow();
    /// @notice Thrown when the starting square root price is greater than MAX_SQRT_PRICE_X96.
    error StartingPriceTooHigh();
    /// @notice Thrown when the EMA window is 0.
    error EmaWindowTooLow();

    /// @notice Creates a new perp.
    /// @param owner The initial owner of the perp.
    /// @param modules The initial set of modules for the perp.
    /// @param emaWindow The EMA window of the perp.
    /// @param salt A salt for unique deployment of the perp.
    /// @return perp The address of the new perp.
    function createPerp(address owner, Modules memory modules, uint24 emaWindow, bytes32 salt)
        external
        returns (address perp);

    /// @notice The protocol-level admin for every market's withdrawal controller.
    function controllerAdmin() external view returns (address);

    /// @notice The protocol-level guardian for every market's withdrawal controller.
    function controllerGuardian() external view returns (address);
}
