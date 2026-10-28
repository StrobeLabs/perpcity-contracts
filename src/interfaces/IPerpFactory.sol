// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { PoolId } from "@uniswap/v4-core/src/types/PoolId.sol";

import { Modules, WithdrawalConfig } from "../libraries/Structs.sol";

/// @title IPerpFactory
/// @notice Creates initialized market proxies, accounting tokens, and withdrawal controllers.
interface IPerpFactory {
    /// @notice Emitted when the Perp implementation used for new markets is set.
    /// @param previousImplementation The previous implementation, or the zero address during construction.
    /// @param implementation The implementation new markets are created with from now on.
    event PerpImplementationSet(address indexed previousImplementation, address indexed implementation);

    /// @notice Emitted when a new perp is created.
    /// @param perp The address of the new perp.
    /// @param poolId The Uniswap V4 pool ID of the new perp.
    /// @param modules The initial set of modules for the new perp.
    /// @param initialIndex The initial index, scaled by 2^96.
    /// @param emaWindow The EMA decay timescale in seconds.
    /// @param latency The maximum beacon-observation age in seconds; zero requires a same-timestamp update.
    /// @param protocolFee The initial cached protocol fee, scaled by 1e6.
    /// @param sqrtPriceX96 The starting square root price, scaled by 2^96.
    /// @param tick The initial tick of the new perp.
    /// @param owner The initial owner of the new perp.
    event PerpCreated(
        address perp,
        PoolId poolId,
        Modules modules,
        uint256 initialIndex,
        uint24 emaWindow,
        uint32 latency,
        uint256 protocolFee,
        uint160 sqrtPriceX96,
        int24 tick,
        address owner
    );

    /// @notice Thrown when the supplied Perp implementation does not report the ERC-1967 implementation slot.
    error InvalidPerpImplementation();

    /// @notice Thrown when a supplied implementation has no runtime code.
    error NotAContract();

    /// @notice Thrown when callback is attempted by any caller other than the PoolManager contract.
    error NotPoolManager();

    /// @notice Thrown when the caller is not the ProtocolFeeManager owner.
    error NotProtocolOwner();

    /// @notice Returns the Perp implementation new markets are created with.
    /// @return The UUPS implementation used for new markets.
    function perpImplementation() external view returns (address);

    /// @notice Sets the Perp implementation for markets created from now on; deployed markets are unaffected.
    /// @dev Only the ProtocolFeeManager owner. Emits {PerpImplementationSet}. The target must have code and report
    /// the ERC-1967 implementation slot via `proxiableUUID`.
    ///
    /// @param implementation A deployed UUPS implementation that accepts `initialize`.
    function setPerpImplementation(address implementation) external;

    /// @notice Creates a new perp as an initialized ERC-1967 proxy of the current implementation.
    /// @dev Emits {PerpCreated}, plus controller, ownership, and accounting-token initialization events.
    ///
    /// Notes:
    /// - Creates accounting-token and controller clones plus a Perp proxy, initializes the pool at the index, and
    /// registers the guard hook atomically.
    /// - The salt is namespaced by the caller. Module registration is informational and is not required.
    ///
    /// Requirements:
    /// - The EMA window and governor must be nonzero; the beacon must be readable, fresh, and within the index
    /// domain.
    /// - The fee module must expose `maxSwapFee`; the challenge window must be nonzero.
    ///
    /// @param owner The initial owner of the perp.
    /// @param governor The market's delayed authority: loosens withdrawal limits and rotates the controller.
    /// @param modules The initial set of modules for the perp.
    /// @param emaWindow The EMA decay timescale in seconds; must be nonzero.
    /// @param latency The maximum beacon-observation age in seconds; zero requires a same-timestamp update.
    /// @param salt A salt for unique deployment of the perp.
    /// @param withdrawalConfig The market's instant-withdrawal bucket and challenge window. There are no factory
    /// defaults; a zero challenge window is rejected, and a zero bucket queues every payout.
    ///
    /// @return perp The address of the new perp proxy.
    function createPerp(
        address owner,
        address governor,
        Modules memory modules,
        uint24 emaWindow,
        uint32 latency,
        bytes32 salt,
        WithdrawalConfig memory withdrawalConfig
    )
        external
        returns (address perp);
}
