// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Modules} from "../libraries/SharedStructs.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";

/// @title IPerpFactory
/// @notice Interface for the PerpFactory contract.
interface IPerpFactory {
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

    error NotPoolManager();
    error StartingPriceTooLow();
    error StartingPriceTooHigh();
    error EmaWindowTooLow();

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
