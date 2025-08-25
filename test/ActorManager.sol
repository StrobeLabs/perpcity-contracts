// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.26;

import {PerpManager} from "../src/PerpManager.sol";

import {IPerpManager} from "../src/interfaces/IPerpManager.sol";
import {ITWAPBeacon} from "../src/interfaces/ITWAPBeacon.sol";
import {FixedPoint96} from "../src/libraries/FixedPoint96.sol";
import {TradingFee} from "../src/libraries/TradingFee.sol";
import {TestnetBeacon} from "../src/testnet/TestnetBeacon.sol";
import {Hybrid} from "./actors/Hybrid.sol";
import {IActor} from "./actors/interfaces/IActor.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Test} from "forge-std/Test.sol";

import {SafeTransferLib} from "solady/utils/SafeTransferLib.sol";

contract ActorManager is Test {
    using SafeTransferLib for address;

    PerpManager public immutable perpManager;
    address public immutable usdc;

    bytes32 public immutable BEACON_BEHAVIOR;
    address public PERP_CREATOR = makeAddr("perp creator");
    address public LIQUIDATOR = makeAddr("liquidator");
    uint256 public immutable MAX_TIME_BETWEEN_ACTIONS;

    PoolId[] public perps;
    ITWAPBeacon[] public beacons;
    IActor[] public actors;

    uint256 public immutable BEACON_DATA_MIN;
    uint256 public immutable BEACON_DATA_MAX;

    struct EnvironmentConfig {
        PerpManager perpManager; // perp manager to interact with
        address usdc; // usdc to use interact with
        ActorConfig[] actorConfigs; // number of each type of actor to create
        uint256 maxTimeBetweenActions; // max time between each action is made in seconds
        string beaconBehavior; // behavior of beacons (e.g. "random", "walk", "constant")
        uint256 initialPerpCount; // number of perps to initialize at the start
        uint256 beaconDataMin; // lower bound of beacon data
        uint256 beaconDataMax; // upper bound of beacon data
        uint256 beaconInitialCardinalityNextMin; // lower bound of randomly selected initial cardinalityNext for beacons
        uint256 beaconInitialCardinalityNextMax; // upper bound of randomly selected initial cardinalityNext for beacons
        IPerpManager.CreatePerpParams perpParamMins; // lower bound of randomly selected params to create perps with
        IPerpManager.CreatePerpParams perpParamMaxes; // upper bound of randomly selected params to create perps with
    }

    struct ActorConfig {
        string actorType; // type of actor (e.g. "hybrid", "maker", "taker")
        uint256 count; // number of actors of this type to create
    }

    constructor(EnvironmentConfig memory config) {
        require(config.perpManager != IPerpManager(address(0)), "perpManager == address(0)");
        require(config.usdc != address(0), "usdc == address(0)");
        require(config.initialPerpCount > 0, "initialPerpCount == 0");
        require(config.actorConfigs.length > 0, "actorConfigs.length == 0");

        // encode and hash beaconBehavior for comparison
        bytes32 beaconBehaviorHash = keccak256(abi.encodePacked(config.beaconBehavior));

        // set beacon behavior based on config
        if (beaconBehaviorHash == keccak256(abi.encodePacked("random"))) {
            BEACON_BEHAVIOR = keccak256(abi.encodePacked("random"));
        } else if (beaconBehaviorHash == keccak256(abi.encodePacked("walk"))) {
            revert("walk beacon behavior not supported yet");
        } else if (beaconBehaviorHash == keccak256(abi.encodePacked("constant"))) {
            revert("constant beacon behavior not supported yet");
        } else {
            revert(string.concat("invalid beacon behavior: ", config.beaconBehavior));
        }

        // set max time between actions
        MAX_TIME_BETWEEN_ACTIONS = config.maxTimeBetweenActions;

        // set perp manager and usdc
        perpManager = config.perpManager;
        usdc = config.usdc;

        // set beacon data min and max
        BEACON_DATA_MIN = config.beaconDataMin;
        BEACON_DATA_MAX = config.beaconDataMax;

        // create beacons and perps based on config
        for (uint256 i = 0; i < config.initialPerpCount; i++) {
            // create beacon with random params
            ITWAPBeacon beacon = new TestnetBeacon(
                address(this), // set ActorManager as the owner (updater) of all beacons
                vm.randomUint(config.beaconDataMin, config.beaconDataMax),
                uint32(vm.randomUint(config.beaconInitialCardinalityNextMin, config.beaconInitialCardinalityNextMax))
            );
            beacons.push(beacon);

            // set random perp params using config
            uint160 startingSqrtPriceX96 = uint160(
                vm.randomUint(config.perpParamMins.startingSqrtPriceX96, config.perpParamMaxes.startingSqrtPriceX96)
            );
            uint32 initialCardinalityNext = uint32(
                vm.randomUint(config.perpParamMins.initialCardinalityNext, config.perpParamMaxes.initialCardinalityNext)
            );
            uint32 makerLockupPeriod =
                uint32(vm.randomUint(config.perpParamMins.makerLockupPeriod, config.perpParamMaxes.makerLockupPeriod));
            uint32 fundingInterval =
                uint32(vm.randomUint(config.perpParamMins.fundingInterval, config.perpParamMaxes.fundingInterval));
            int24 tickSpacing = int24(
                int256(
                    vm.randomUint(uint24(config.perpParamMins.tickSpacing), uint24(config.perpParamMaxes.tickSpacing))
                )
            );
            uint32 twapWindow = uint32(vm.randomUint(config.perpParamMins.twapWindow, config.perpParamMaxes.twapWindow));
            uint128 tradingFeeCreatorSplitX96 = uint128(
                vm.randomUint(
                    config.perpParamMins.tradingFeeCreatorSplitX96, config.perpParamMaxes.tradingFeeCreatorSplitX96
                )
            );
            uint128 tradingFeeInsuranceSplitX96 = uint128(
                vm.randomUint(
                    config.perpParamMins.tradingFeeInsuranceSplitX96, config.perpParamMaxes.tradingFeeInsuranceSplitX96
                )
            );
            uint128 priceImpactBandX96 = uint128(
                vm.randomUint(config.perpParamMins.priceImpactBandX96, config.perpParamMaxes.priceImpactBandX96)
            );
            uint128 maxOpeningLevX96 =
                uint128(vm.randomUint(config.perpParamMins.maxOpeningLevX96, config.perpParamMaxes.maxOpeningLevX96));
            uint128 liquidationLevX96 =
                uint128(vm.randomUint(config.perpParamMins.liquidationLevX96, config.perpParamMaxes.liquidationLevX96));
            uint128 liquidationFeeX96 =
                uint128(vm.randomUint(config.perpParamMins.liquidationFeeX96, config.perpParamMaxes.liquidationFeeX96));
            uint128 liquidatorFeeSplitX96 = uint128(
                vm.randomUint(config.perpParamMins.liquidatorFeeSplitX96, config.perpParamMaxes.liquidatorFeeSplitX96)
            );
            uint128 marketDeathThresholdX96 = uint128(
                vm.randomUint(
                    config.perpParamMins.marketDeathThresholdX96, config.perpParamMaxes.marketDeathThresholdX96
                )
            );
            TradingFee.Config memory tradingFeeConfig = TradingFee.Config({
                baseFeeX96: uint128(
                    vm.randomUint(
                        config.perpParamMins.tradingFeeConfig.baseFeeX96, config.perpParamMaxes.tradingFeeConfig.baseFeeX96
                    )
                ),
                startFeeX96: uint128(
                    vm.randomUint(
                        config.perpParamMins.tradingFeeConfig.startFeeX96,
                        config.perpParamMaxes.tradingFeeConfig.startFeeX96
                    )
                ),
                targetFeeX96: uint128(
                    vm.randomUint(
                        config.perpParamMins.tradingFeeConfig.targetFeeX96,
                        config.perpParamMaxes.tradingFeeConfig.targetFeeX96
                    )
                ),
                decay: uint128(
                    vm.randomUint(config.perpParamMins.tradingFeeConfig.decay, config.perpParamMaxes.tradingFeeConfig.decay)
                ),
                volatilityScalerX96: uint128(
                    vm.randomUint(
                        config.perpParamMins.tradingFeeConfig.volatilityScalerX96,
                        config.perpParamMaxes.tradingFeeConfig.volatilityScalerX96
                    )
                ),
                maxFeeMultiplierX96: uint128(
                    vm.randomUint(
                        config.perpParamMins.tradingFeeConfig.maxFeeMultiplierX96,
                        config.perpParamMaxes.tradingFeeConfig.maxFeeMultiplierX96
                    )
                )
            });

            // create perp with random params
            vm.startPrank(PERP_CREATOR);

            // give PERP_CREATOR the creation fee, and have them approve the perp manager to spend it
            deal(usdc, PERP_CREATOR, perpManager.CREATION_FEE_AMT());
            usdc.safeApprove(address(perpManager), perpManager.CREATION_FEE_AMT());

            perps.push(
                perpManager.createPerp(
                    IPerpManager.CreatePerpParams({
                        startingSqrtPriceX96: startingSqrtPriceX96,
                        initialCardinalityNext: initialCardinalityNext,
                        makerLockupPeriod: makerLockupPeriod,
                        fundingInterval: fundingInterval,
                        beacon: address(beacon),
                        tickSpacing: tickSpacing,
                        twapWindow: twapWindow,
                        tradingFeeCreatorSplitX96: tradingFeeCreatorSplitX96,
                        tradingFeeInsuranceSplitX96: tradingFeeInsuranceSplitX96,
                        priceImpactBandX96: priceImpactBandX96,
                        maxOpeningLevX96: maxOpeningLevX96,
                        liquidationLevX96: liquidationLevX96,
                        liquidationFeeX96: liquidationFeeX96,
                        liquidatorFeeSplitX96: liquidatorFeeSplitX96,
                        marketDeathThresholdX96: marketDeathThresholdX96,
                        tradingFeeConfig: tradingFeeConfig
                    })
                )
            );

            vm.stopPrank();
        }

        // create actors based on config
        for (uint256 i = 0; i < config.actorConfigs.length; i++) {
            for (uint256 j = 0; j < config.actorConfigs[i].count; j++) {
                IActor actor = createActor(config.actorConfigs[i].actorType);
                actors.push(actor);
            }
        }
    }

    // create and return an actor based on the actor type
    function createActor(string memory actorType) public returns (IActor actor) {
        if (keccak256(abi.encodePacked(actorType)) == keccak256(abi.encodePacked("hybrid"))) {
            actor = new Hybrid();
        } else if (keccak256(abi.encodePacked(actorType)) == keccak256(abi.encodePacked("maker"))) {
            revert("maker actor type not supported yet");
        } else if (keccak256(abi.encodePacked(actorType)) == keccak256(abi.encodePacked("taker"))) {
            revert("taker actor type not supported yet");
        } else {
            revert(string.concat("invalid actor type: ", actorType));
        }
    }

    // update a random beacon's data based on set beacon behavior
    function updateRandomBeacon() public {
        uint256 data;

        if (BEACON_BEHAVIOR == keccak256(abi.encodePacked("random"))) {
            data = vm.randomUint(BEACON_DATA_MIN, BEACON_DATA_MAX);
        } else if (BEACON_BEHAVIOR == keccak256(abi.encodePacked("walk"))) {
            revert("walk beacon behavior not supported yet");
        } else if (BEACON_BEHAVIOR == keccak256(abi.encodePacked("constant"))) {
            revert("constant beacon behavior not supported yet");
        } else {
            revert("invalid beacon behavior");
        }

        // get a random beacon
        uint256 randomBeaconIndex = vm.randomUint(0, beacons.length - 1);

        bytes memory proof = new bytes(0); // arbitrary proof, not used for testnet beacons
        bytes memory publicSignals = abi.encode(data); // public signals is the data to update the beacon with

        // update the random beacon
        beacons[randomBeaconIndex].updateData(proof, publicSignals);
    }

    function makeRandomActorAct() public {
        // get a random actor and perp
        uint256 randomActorIndex = vm.randomUint(0, actors.length - 1);
        uint256 randomPerpIndex = vm.randomUint(0, perps.length - 1);

        actors[randomActorIndex].act(perpManager, perps[randomPerpIndex]);
    }

    function skipRandomTime() public {
        // cap max time to skip to MAX_TIME_BETWEEN_ACTIONS
        uint256 timeToSkip = vm.randomUint(0, MAX_TIME_BETWEEN_ACTIONS);
        // skip time until we reach timeUntilAction, checking for liquidations every 1 hour
        // uint256 startingTimestamp = this.time();
        // while (this.time() < startingTimestamp + timeToSkip) {
        //     skip(1 hours);
        //     checkForLiquidations();
        // }

        skip(timeToSkip);

        checkForLiquidations();
    }

    function checkForLiquidations() public {
        // min / max out params so closes wont revert
        IPerpManager.ClosePositionParams memory closePositionParams = IPerpManager.ClosePositionParams({
            posId: 0,
            minAmt0Out: 0,
            minAmt1Out: 0,
            maxAmt1In: type(uint128).max,
            timeout: type(uint32).max
        });

        vm.startPrank(LIQUIDATOR);

        // loops through all perps to try closing maker and taker positions
        for (uint256 i = 0; i < perps.length; i++) {
            // loop through all maker position in the current perp
            (,,,,,,,,,,,,, uint128 nextMakerPosId,,,,,,,,,,,,) = perpManager.perps(perps[i]);
            for (uint128 j = nextMakerPosId; j > 0; j--) {
                // make sure the position exists
                IPerpManager.MakerPos memory makerPos = perpManager.getMakerPosition(perps[i], j);
                if (makerPos.holder != address(0)) {
                    // set the position id to close and try to close it
                    closePositionParams.posId = j;
                    try perpManager.closeMakerPosition(perps[i], closePositionParams) {} catch {}
                }
            }

            // loop through all taker position in the current perp
            (,,,,,,,,,,,,,, uint128 nextTakerPosId,,,,,,,,,,,) = perpManager.perps(perps[i]);
            for (uint128 j = nextTakerPosId; j > 0; j--) {
                // make sure the position exists
                IPerpManager.TakerPos memory takerPos = perpManager.getTakerPosition(perps[i], j);
                if (takerPos.holder != address(0)) {
                    // set the position id to close and try to close it
                    closePositionParams.posId = j;
                    try perpManager.closeTakerPosition(perps[i], closePositionParams) {} catch {}
                }
            }
        }

        vm.stopPrank();
    }

    // utility function to get current block timestamp
    // when compiling with via_ir, block.timestamp will be cached and not updated
    function time() external view returns (uint256) {
        return block.timestamp;
    }

    // main function targeted by Invariant.sol to control time, beacons, perps, actors, and liquidations
    function brain(uint256 numBeaconsToUpdate, uint256 numActorActions) public {
        // skip time before starting the brain function
        skipRandomTime();

        // get random number of beacons and actors to update
        numBeaconsToUpdate = bound(numBeaconsToUpdate, 0, beacons.length);
        numActorActions = bound(numActorActions, 0, actors.length);

        // set up counters for the number of beacons and actors updated and acted
        uint256 totalActions = numBeaconsToUpdate + numActorActions;
        uint256 beaconsUpdated;
        uint256 actorsActed;

        // loop through all actions, updating beacons and actors in random order
        for (uint256 i = 0; i < totalActions; i++) {
            bool updateBeacon = vm.randomBool(); // whether to update a beacon or make an actor act

            // if beacon update is chosen, update a random beacon as long as we haven't updated the max number of beacons
            if (updateBeacon && beaconsUpdated < numBeaconsToUpdate || actorsActed == numActorActions) {
                updateRandomBeacon();
                beaconsUpdated++;
            } else {
                makeRandomActorAct();
                actorsActed++;
            }

            // skip time after each action
            skipRandomTime();
        }
    }
}
