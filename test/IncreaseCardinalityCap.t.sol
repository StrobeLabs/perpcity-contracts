// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {PerpManagerTestBase} from "./base/PerpManagerTestBase.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";

contract IncreaseCardinalityCapTest is PerpManagerTestBase {
    function testFuzz_IncreaseCardinalityCap(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs,
        uint16 nextCap1,
        uint16 nextCap2,
        address caller1,
        address caller2
    ) public {
        vm.assume(caller1 != address(0));
        vm.assume(caller2 != address(0));

        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);
        PoolId perpId = createPerp(perpInputs, beacon);

        uint16 capBefore = perpManager.cardinalityCap(perpId);

        vm.prank(caller1);
        perpManager.increaseCardinalityCap(perpId, nextCap1);

        uint16 capAfterFirstIncrease = nextCap1 > capBefore ? nextCap1 : capBefore;
        assertEq(perpManager.cardinalityCap(perpId), capAfterFirstIncrease);

        vm.prank(caller2);
        perpManager.increaseCardinalityCap(perpId, nextCap2);

        uint16 capAfterSecondIncrease = nextCap2 > capAfterFirstIncrease ? nextCap2 : capAfterFirstIncrease;
        assertEq(perpManager.cardinalityCap(perpId), capAfterSecondIncrease);
    }

    // TODO: test twAvg differences between two scenarios with different cardinality caps
}
