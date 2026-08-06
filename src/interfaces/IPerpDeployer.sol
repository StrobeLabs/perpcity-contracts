// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Modules} from "../libraries/Structs.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IProtocolFeeManager} from "./IProtocolFeeManager.sol";

/// @title IPerpDeployer
/// @notice Interface for the PerpDeployer contract.
interface IPerpDeployer {
    /// @notice Deploys a new Perp.
    /// @param protocolFeeManager The protocol fee manager the perp caches its protocol fee from.
    /// @param protocolFee The current protocol fee.
    /// @param owner The initial owner of the perp.
    /// @param name The name of the perp position NFT.
    /// @param symbol The symbol of the perp position NFT.
    /// @param tokenUri The token URI of the perp position NFT.
    /// @param modules The initial set of modules for the perp.
    /// @param poolKey The Uniswap V4 pool key backing the perp.
    /// @param emaWindow The EMA window of the perp.
    /// @param index The initial index of the perp.
    /// @return perp The address of the new perp.
    function deployPerp(
        IProtocolFeeManager protocolFeeManager,
        uint256 protocolFee,
        address owner,
        string memory name,
        string memory symbol,
        string memory tokenUri,
        Modules memory modules,
        PoolKey memory poolKey,
        uint24 emaWindow,
        uint128 index
    ) external returns (address perp);
}
