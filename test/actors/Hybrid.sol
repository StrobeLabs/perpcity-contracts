// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.26;

import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {IActor} from "./interfaces/IActor.sol";

contract Hybrid is IActor {
    function act(PoolId poolId) external {
        // TODO: implement
    }
}