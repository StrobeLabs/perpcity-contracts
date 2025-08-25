// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.26;

import {PerpManager} from "../../../src/PerpManager.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";

interface IActor {
    function act(PerpManager perpManager, PoolId poolId) external;
}
