// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Modules} from "../libraries/Structs.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";

/// @title IPerpFactory
/// @notice Interface for the PerpFactory contract.
interface IPerpFactory {
    /// @notice Emitted when the implementation used for new markets is set.
    /// @param previousImplementation The previous implementation, or zero during factory construction.
    /// @param implementation The implementation used for subsequent market creation.
    event PerpImplementationSet(address indexed previousImplementation, address indexed implementation);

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
    /// @param name The name of the new perp position NFT.
    /// @param symbol The symbol of the new perp position NFT.
    /// @param tokenUri The token URI of the new perp position NFT.
    event PerpCreated(
        address perp,
        PoolId poolId,
        Modules modules,
        uint256 initialIndex,
        uint24 emaWindow,
        uint256 protocolFee,
        uint160 sqrtPriceX96,
        int24 tick,
        address owner,
        string name,
        string symbol,
        string tokenUri
    );

    /// @notice Thrown when the supplied implementation is not UUPS-compatible.
    error InvalidPerpImplementation();

    /// @notice Thrown when the caller is not the current owner of the protocol fee manager.
    error NotProtocolOwner();

    /// @notice Thrown when callback is attempted by any caller other than the PoolManager contract.
    error NotPoolManager();
    /// @notice Thrown when the starting square root price is less than MIN_SQRT_PRICE_X96.
    error StartingPriceTooLow();
    /// @notice Thrown when the starting square root price is greater than MAX_SQRT_PRICE_X96.
    error StartingPriceTooHigh();
    /// @notice Thrown when the EMA window is 0.
    error EmaWindowTooLow();

    /// @notice Sets the implementation used to create new market proxies.
    /// @dev Only the current ProtocolFeeManager owner may call this function. Existing markets are unaffected.
    /// @param implementation A deployed UUPS implementation compatible with Perp initialization.
    function setPerpImplementation(address implementation) external;

    /// @notice Creates a new perp.
    /// @param owner The initial owner of the perp.
    /// @param name The name of the perp position NFT.
    /// @param symbol The symbol of the perp position NFT.
    /// @param tokenUri The token URI of the perp position NFT.
    /// @param modules The initial set of modules for the perp.
    /// @param emaWindow The EMA window of the perp.
    /// @param salt A salt for unique deployment of the perp.
    /// @return perp The address of the new perp.
    function createPerp(
        address owner,
        string memory name,
        string memory symbol,
        string memory tokenUri,
        Modules memory modules,
        uint24 emaWindow,
        bytes32 salt
    ) external returns (address perp);
}
