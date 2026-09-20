// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {PerpLogic} from "../../../src/libraries/PerpLogic.sol";
import {PerpUtilizationLogic} from "../../../src/libraries/PerpUtilizationLogic.sol";
import {Q96, E6} from "../../../src/libraries/Constants.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";

contract UtilizationFuzzTest is Test {
    using FixedPointMathLib for uint256;

    function testFuzz_split_ConservesCharges(uint128 oi, uint128 cap, uint128 feePerPerpX96) public pure {
        (uint256 makerReward, uint256 reserveX96) = PerpUtilizationLogic.split(feePerPerpX96, oi, cap);
        uint256 charge = uint256(feePerPerpX96).fullMulDivUp(oi, Q96);
        uint256 claims = makerReward + reserveX96.fullMulDiv(oi, Q96);
        assertLe(claims, charge);
        assertLe(charge - claims, 2);
        assertLe(makerReward, uint256(feePerPerpX96).fullMulDiv(uint256(oi).min(cap), Q96));
        if (cap == 0) assertEq(makerReward, 0);
        if (cap >= oi) assertEq(reserveX96, 0);
    }

    function testFuzz_utilization_ClampsToFullBucket(uint128 oi, uint128 cap) public pure {
        uint256 bucket = PerpLogic.utilization(oi, cap);
        assertLe(bucket, E6);
        if (cap == 0 || oi >= cap) assertEq(bucket, E6);
        else assertEq(bucket, uint256(oi).fullMulDiv(E6, cap));
    }
}
