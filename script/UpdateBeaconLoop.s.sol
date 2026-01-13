// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {GBMBeacon} from "../src/beacons/gbm/GBMBeacon.sol";
import {VacuousVerifier} from "../src/beacons/verifiers/VacuousVerifier.sol";
import {IVerifierWrapper} from "../src/interfaces/beacons/IVerifierWrapper.sol";
import {SCALE_1E6, UINT_Q96} from "../src/libraries/Constants.sol";
import {Script, console2} from "forge-std/Script.sol";

contract UpdateBeaconLoop is Script {
    /// @notice Whether confidence values should be greater than 0.5
    bool public confidenceAboveHalf;

    uint256 public constant LOOP_COUNT = 100;
    address owner = vm.envAddress("OWNER");

    function run() public {
        // Deploy VacuousVerifier
        VacuousVerifier verifier = new VacuousVerifier();
        console2.log("VacuousVerifier deployed at:", address(verifier));

        // Deploy GBMBeacon with initial value of 50 (scaled by Q96)
        uint256 initialIndexX96 = 50 * UINT_Q96;
        uint256 thresholdX96 = UINT_Q96 / 2; // 0.5 scaled by Q96
        uint256 scalingFactor = 1e18 / 2;
        uint256 sigmaBase = 0.01e18; // 1% base volatility
        uint256 positiveRate = 0.5e18; // 50% positive rate (no bias)

        GBMBeacon beacon = new GBMBeacon(
            IVerifierWrapper(address(verifier)),
            owner,
            initialIndexX96,
            100, // cardinality cap
            thresholdX96,
            scalingFactor,
            sigmaBase,
            positiveRate
        );
        console2.log("GBMBeacon deployed at:", address(beacon));
        console2.log("Initial index: %6e", beacon.data() * SCALE_1E6 / UINT_Q96);
        console2.log("---");

        vm.startPrank(owner);

        for (uint256 i = 0; i < LOOP_COUNT; i++) {
            // Generate random confidence value
            uint256 confidenceX96 = vm.randomUint(0, UINT_Q96);

            // Create proof and public signals (proof can be empty for VacuousVerifier)
            bytes memory proof = abi.encode(block.timestamp);
            bytes memory publicSignals = abi.encode(confidenceX96);

            // Warp time forward so each update has a different timestamp
            vm.warp(block.timestamp + 30);

            // Update the beacon
            beacon.updateData(proof, publicSignals);

            // Get new data and print
            console2.log("Index: %6e", beacon.data() * SCALE_1E6 / UINT_Q96);
        }

        vm.stopPrank();

        console2.log("---");
        console2.log("Final index: %6e", beacon.data() * SCALE_1E6 / UINT_Q96);
    }
}
