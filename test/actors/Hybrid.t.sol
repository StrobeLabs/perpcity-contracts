// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {IActor} from "./interfaces/IActor.sol";
import {PerpManager} from "../../src/PerpManager.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {IPerpManager} from "../../src/interfaces/IPerpManager.sol";
import {FixedPoint96} from "@uniswap/v4-core/src/libraries/FixedPoint96.sol";

contract Hybrid is IActor, Test {
    mapping(PoolId => uint256[]) public makerPositions;
    mapping(PoolId => uint256[]) public takerPositions;

    function act(PerpManager perpManager, PoolId poolId) external {
        // bools for whether there are open maker or taker positions
        bool openMakerPositions = makerPositions[poolId].length > 0;
        bool openTakerPositions = takerPositions[poolId].length > 0;

        uint256 posibleActions = 1; // actor can open a position

        if (openMakerPositions || openTakerPositions) posibleActions += 2; // actor can add margin or close a position

        // get a random action to take
        uint256 action = vm.randomUint(1, posibleActions);

        // whether actor is opening a maker or taker position (only if opening a position)
        bool isMakerOpen = vm.randomBool();

        // whether actor is modifying a maker or taker position (only if adding margin to / closing a position)
        bool isMakerModification = isMakerOpen;
        if (!openMakerPositions) isMakerModification = false;
        else if (!openTakerPositions) isMakerModification = true;

        uint256 margin = vm.randomUint(1e6, 100e6);
        uint256 leverageX96 = vm.randomUint(1, FixedPoint96.Q96);

        if (action == 1) { // open a position
            if (isMakerOpen) {
                // IPerpManager.OpenMakerPositionParams memory params = IPerpManager.OpenMakerPositionParams({
                //     margin: vm.randomUint(100e6, 1000e6),
                //     liquidity: vm.randomUint(100e6, 1000e6),
                //     tickLower: vm.randomInt(-887272, 887272),
                //     tickUpper: vm.randomInt(-887272, 887272),
                //     maxAmt0In: vm.randomUint(100e6, 1000e6),
                //     maxAmt1In: vm.randomUint(100e6, 1000e6),
                //     timeout: 1
                // });
            } else {
                
            }
        } else if (action == 2) { // add margin to a position
            
        } else if (action == 3) { // close a position
            
        }
    }
}