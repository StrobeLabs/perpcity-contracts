// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { Test } from "forge-std/Test.sol";
import { Q96 } from "src/libraries/Constants.sol";
import { PricePair } from "src/libraries/Structs.sol";
import { Funding } from "src/modules/Funding.sol";
import { DeployZeroFunding } from "./../../../script/DeployZeroFunding.s.sol";

contract DeployZeroFundingTest is Test {
    function test_deployZeroFunding_AnswersZero() public {
        address owner = makeAddr("owner");
        vm.setEnv("OWNER", vm.toString(owner));

        Funding zeroFunding = (new DeployZeroFunding()).run();

        assertEq(zeroFunding.owner(), owner);
        assertEq(zeroFunding.maxFundingPerDayPercent(), 0);
        assertEq(zeroFunding.fundingRateMultiplier(), 0);
    }

    /// @dev Whatever the spread between the AMM and the index, the module answers zero.
    function testFuzz_deployZeroFunding_ZeroForAnySpread(uint128 amm, uint128 index, uint256 mark) public {
        vm.setEnv("OWNER", vm.toString(makeAddr("owner")));
        Funding zeroFunding = (new DeployZeroFunding()).run();
        amm = uint128(bound(amm, 1, type(uint128).max));
        index = uint128(bound(index, 1, type(uint128).max));
        mark = bound(mark, 1, Q96 * 1e6);
        PricePair memory prices = PricePair({ ammPrice: amm, index: index });
        assertEq(zeroFunding.funding(prices, prices, mark), 0);
    }
}
