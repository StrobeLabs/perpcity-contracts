// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

/// @title IPerpGuardHook
/// @notice Interface for the PerpGuardHook contract.
interface IPerpGuardHook {
    error UnauthorizedPoolAction();

    function registerPerp(PoolKey calldata key, address perp) external;
}
