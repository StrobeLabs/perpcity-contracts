// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {MAX_SQRT_PRICE_X96} from "../src/libraries/Constants.sol";
import {PerpManagerTestBase} from "./base/PerpManagerTestBase.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";

contract IncreaseCardinalityCapTest is PerpManagerTestBase {
    /// @dev perps are created with a registered beacon, registered modules, and a starting sqrt price bounded from
    ///      MAX_SQRT_PRICE_X96 - MAX_SQRT_PRICE_X96 to ensure successful creation
    function testFuzz_IncreaseCardinalityCap(uint16 nextCap1, uint16 nextCap2) public {
        (, PoolId perpId) = environment(
            Environment({
                initialBeaconIndexX96: vm.randomUint(),
                initialBeaconCardinalityCap: uint16(vm.randomUint(0, type(uint16).max)),
                registerBeacon: true,
                registerFees: true,
                registerMarginRatios: true,
                registerLockup: true,
                registerSqrtPriceImpactLimit: true,
                createPerp: true,
                perpCreator: vm.randomAddress(),
                startingSqrtPriceX96: uint160(vm.randomUint(MAX_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96))
            })
        );

        uint16 capBefore = perpManager.cardinalityCap(perpId);

        address caller1 = vm.randomAddress();
        address caller2 = vm.randomAddress();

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
