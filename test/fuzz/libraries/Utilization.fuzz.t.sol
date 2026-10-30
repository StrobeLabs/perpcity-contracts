// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { Q96 } from "src/libraries/Constants.sol";

import { Base } from "../../Base.sol";

contract UtilizationFuzzTest is Base {
    using FixedPointMathLib for uint256;

    // Happy paths

    function testFuzz_split_ConservesCharges(uint128 oi, uint128 cap, uint128 feePerPerpX96) public view {
        (uint256 makerReward, uint256 reserveX96) = perp.split(feePerPerpX96, oi, cap);
        uint256 charge = uint256(feePerPerpX96).fullMulDivUp(oi, Q96);
        uint256 claims = makerReward + reserveX96.fullMulDiv(oi, Q96);
        assertLe(claims, charge);
        assertLe(charge - claims, 2);
        assertLe(makerReward, uint256(feePerPerpX96).fullMulDiv(uint256(oi).min(cap), Q96));
        if (cap == 0) assertEq(makerReward, 0);
        if (cap >= oi) assertEq(reserveX96, 0);
    }
}
