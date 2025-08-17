// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {IPerpManager} from "../src/interfaces/IPerpManager.sol";
import {Hybrid} from "./actors/Hybrid.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {ITWAPBeacon} from "../src/interfaces/ITWAPBeacon.sol";
import {TestnetBeacon} from "../src/testnet/TestnetBeacon.sol";
import {IActor} from "./actors/interfaces/IActor.sol";
import {FixedPoint96} from "../src/libraries/FixedPoint96.sol";

contract ActorManager is Test{
    IPerpManager public immutable perpManager;
    address public immutable usdc;

    bytes32 public immutable BEACON_BEHAVIOR;
    address public immutable PERP_CREATOR;

    PoolId[] public perps;
    ITWAPBeacon[] public beacons;
    IActor[] public actors;

    struct EnvironmentConfig {
        IPerpManager perpManager; // perp manager to interact with
        address usdc; // usdc to use interact with
        ActorConfig[] actorConfigs; // number of each type of actor to create
        string beaconBehavior; // behavior of beacons (e.g. "random", "walk", "constant")
        uint256 initialPerpCount; // number of perps to initialize at the start
        uint256 beaconInitialDataMin; // lower bound of randomly selected initial data for beacons
        uint256 beaconInitialDataMax; // upper bound of randomly selected initial data for beacons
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

        // set perp manager and usdc
        perpManager = config.perpManager;
        usdc = config.usdc;

        // create beacons and perps based on config
        for (uint256 i = 0; i < config.initialPerpCount; i++) {
            // create beacon with random params
            ITWAPBeacon beacon = new TestnetBeacon(
                address(this), // set ActorManager as the owner (updater) of all beacons
                vm.randomUint(config.beaconInitialDataMin, config.beaconInitialDataMax),
                uint32(vm.randomUint(config.beaconInitialCardinalityNextMin, config.beaconInitialCardinalityNextMax))
            );

            // create perp with random params
            perps[i] = perpManager.createPerp(IPerpManager.CreatePerpParams({
                startingSqrtPriceX96: uint160(vm.randomUint(config.perpParamMins.startingSqrtPriceX96, config.perpParamMaxes.startingSqrtPriceX96)),
                initialCardinalityNext: uint32(vm.randomUint(config.perpParamMins.initialCardinalityNext, config.perpParamMaxes.initialCardinalityNext)),
                makerLockupPeriod: uint32(vm.randomUint(config.perpParamMins.makerLockupPeriod, config.perpParamMaxes.makerLockupPeriod)),
                fundingInterval: uint32(vm.randomUint(config.perpParamMins.fundingInterval, config.perpParamMaxes.fundingInterval)),
                beacon: address(beacon),
                tickSpacing: int24(vm.randomUint(uint24(config.perpParamMins.tickSpacing), uint24(config.perpParamMaxes.tickSpacing))),
                tradingFee: uint24(vm.randomUint(config.perpParamMins.tradingFee, config.perpParamMaxes.tradingFee)),
                twapWindow: uint32(vm.randomUint(config.perpParamMins.twapWindow, config.perpParamMaxes.twapWindow)),
                tradingFeeCreatorSplitX96: uint128(vm.randomUint(config.perpParamMins.tradingFeeCreatorSplitX96, config.perpParamMaxes.tradingFeeCreatorSplitX96)),
                tradingFeeInsuranceSplitX96: vm.randomUint(config.perpParamMins.tradingFeeInsuranceSplitX96, config.perpParamMaxes.tradingFeeInsuranceSplitX96),
                priceImpactBandX96: vm.randomUint(config.perpParamMins.priceImpactBandX96, config.perpParamMaxes.priceImpactBandX96),
                maxOpeningLevX96: vm.randomUint(config.perpParamMins.maxOpeningLevX96, config.perpParamMaxes.maxOpeningLevX96),
                liquidationLevX96: vm.randomUint(config.perpParamMins.liquidationLevX96, config.perpParamMaxes.liquidationLevX96),
                liquidationFeeX96: vm.randomUint(config.perpParamMins.liquidationFeeX96, config.perpParamMaxes.liquidationFeeX96),
                liquidatorFeeSplitX96: vm.randomUint(config.perpParamMins.liquidatorFeeSplitX96, config.perpParamMaxes.liquidatorFeeSplitX96),
                marketDeathThresholdX96: vm.randomUint(config.perpParamMins.marketDeathThresholdX96, config.perpParamMaxes.marketDeathThresholdX96)
            }));
        }

        // create actors based on config
        for (uint256 i = 0; i < config.actorConfigs.length; i++) {
            for (uint256 j = 0; j < config.actorConfigs[i].count; j++) {
                actors.push(createActor(config.actorConfigs[i].actorType));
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

    // update beacons[index]'s data; data should be the index price in Q96
    function updateBeacon(uint256 index, uint256 data) public {
        bytes memory proof = new bytes(0); // arbitrary proof, not used for testnet beacons
        bytes memory publicSignals = abi.encode(data); // public signals is the data to update the beacon with

        beacons[index].updateData(proof, publicSignals);
    }

    // main function targeted by Invariant.sol to control time, beacons, perps, and actors
    function brain(uint256 timeUntilAction) public {
        // skip time until we reach timeUntilAction, checking for liquidations at each second
        while (block.timestamp < block.timestamp + timeUntilAction) {
            skip(1);
            // check for liquidations
        }

        // update beacons

    }
}