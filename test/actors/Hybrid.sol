// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {IActor} from "./interfaces/IActor.sol";
import {PerpManager} from "../../src/PerpManager.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {IPerpManager} from "../../src/interfaces/IPerpManager.sol";
import {FixedPoint96} from "@uniswap/v4-core/src/libraries/FixedPoint96.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {TokenMath} from "../../src/libraries/TokenMath.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";

contract Hybrid is IActor, Test {
    using FixedPointMathLib for uint256;
    using TokenMath for uint256;
    using SafeTransferLib for address;

    mapping(PoolId => uint128[]) public makerPositions;
    mapping(PoolId => uint128[]) public takerPositions;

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

        uint256 margin = vm.randomUint(1e6, 500e6);

        (,,,address usdc) = perpManager.c();
        deal(usdc, address(this), margin);
        usdc.safeApprove(address(perpManager), margin);

        (,,,,,,,,,,,,,,,,uint256 maxLeverage,,,,,,,,,) = perpManager.perps(poolId);
        uint256 leverageX96 = vm.randomUint(1, maxLeverage);

        if (action == 1) { // open a position
            if (isMakerOpen) {
                // get a random tick lower
                int24 tickLower = int24(int256(vm.randomUint(0, 887272)));
                bool isTickLowerNegative = vm.randomBool();
                tickLower = isTickLowerNegative ? -tickLower : tickLower;
                // tick lower can't be 887272 because max upper tick is 887272
                if (tickLower == 887272) tickLower--;

                // get a random tick upper that is greater than tickLower but less than 887272
                uint256 availableRange = uint256(int256(887272 - tickLower));
                uint256 tickUpperOffset = vm.randomUint(1, availableRange);
                int24 tickUpper = tickLower + int24(int256(tickUpperOffset));

                uint128 liquidity = LiquidityAmounts.getLiquidityForAmount1(
                    TickMath.getSqrtPriceAtTick(tickLower),
                    TickMath.getSqrtPriceAtTick(tickUpper),
                    margin.scale6To18().mulDiv(leverageX96, FixedPoint96.Q96)
                );

                IPerpManager.OpenMakerPositionParams memory params = IPerpManager.OpenMakerPositionParams({
                    margin: uint128(margin),
                    liquidity: liquidity,
                    tickLower: tickLower,
                    tickUpper: tickUpper,
                    maxAmt0In: type(uint128).max,
                    maxAmt1In: type(uint128).max,
                    timeout: 1
                });

                perpManager.openMakerPosition(poolId, params);
            } else {
                IPerpManager.OpenTakerPositionParams memory params = IPerpManager.OpenTakerPositionParams({
                    isLong: vm.randomBool(),
                    margin: uint128(margin),
                    levX96: uint128(leverageX96),
                    minAmt0Out: 0,
                    maxAmt0In: type(uint128).max,
                    timeout: 1
                });

                perpManager.openTakerPosition(poolId, params);
            }
        } else if (action == 2) { // add margin to a position
            IPerpManager.AddMarginParams memory params = IPerpManager.AddMarginParams({
                    posId: 0,
                    margin: uint128(margin)
                });

            if (isMakerModification) {
                uint256 makerPositionIndex = vm.randomUint(0, makerPositions[poolId].length - 1);
                params.posId = makerPositions[poolId][makerPositionIndex];
                perpManager.addMakerMargin(poolId, params);
            } else {
                uint256 takerPositionIndex = vm.randomUint(0, takerPositions[poolId].length - 1);
                params.posId = takerPositions[poolId][takerPositionIndex];
                perpManager.addTakerMargin(poolId, params);
            }
        } else if (action == 3) { // close a position
            IPerpManager.ClosePositionParams memory params = IPerpManager.ClosePositionParams({
                posId: 0,
                minAmt0Out: 0,
                minAmt1Out: 0,
                maxAmt1In: type(uint128).max,
                timeout: 1
            });

            if (isMakerModification) {
                uint256 makerPositionIndex = vm.randomUint(0, makerPositions[poolId].length - 1);
                params.posId = makerPositions[poolId][makerPositionIndex];
                perpManager.closeMakerPosition(poolId, params);
            } else {
                uint256 takerPositionIndex = vm.randomUint(0, takerPositions[poolId].length - 1);
                params.posId = takerPositions[poolId][takerPositionIndex];
                perpManager.closeTakerPosition(poolId, params);
            }
        }
    }
}