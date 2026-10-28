// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { IUnlockCallback } from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { ModifyLiquidityParams, SwapParams } from "@uniswap/v4-core/src/types/PoolOperation.sol";
import { MIN_SWAP_SQRT_PRICE, POOL_MANAGER, TICK_SPACING } from "src/libraries/Constants.sol";

/// @dev The pool mutations an intruder attempts.
enum PoolAction {
    AddLiquidity,
    RemoveLiquidity,
    Swap,
    Donate
}

/// @dev Any V4 caller that is not the pool's registered Perp: every mutation it attempts must be rejected by
/// the guard hook, so pool liquidity and price can only change through a Perp path that updates the
/// capacity ledgers.
contract PoolIntruder is IUnlockCallback {
    PoolKey internal key;

    constructor(PoolKey memory key_) {
        key = key_;
    }

    function attack(PoolAction action) external {
        POOL_MANAGER.unlock(abi.encode(action));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        PoolAction action = abi.decode(data, (PoolAction));
        if (action == PoolAction.AddLiquidity) {
            POOL_MANAGER.modifyLiquidity(key, ModifyLiquidityParams(-TICK_SPACING, TICK_SPACING, 1e6, 0), "");
        } else if (action == PoolAction.RemoveLiquidity) {
            POOL_MANAGER.modifyLiquidity(key, ModifyLiquidityParams(-TICK_SPACING, TICK_SPACING, -1, 0), "");
        } else if (action == PoolAction.Swap) {
            POOL_MANAGER.swap(key, SwapParams(true, -1, MIN_SWAP_SQRT_PRICE), "");
        } else {
            POOL_MANAGER.donate(key, 1, 1, "");
        }
        return "";
    }
}
