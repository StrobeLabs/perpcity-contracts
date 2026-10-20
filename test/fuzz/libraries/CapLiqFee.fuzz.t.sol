// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {PerpLogic} from "src/libraries/PerpLogic.sol";

contract CapLiqFeeFuzzTest is Test {
    function testFuzz_capLiqFee_RewardDoesNotIncreaseBadDebt(uint256 nominal, int256 equity) public pure {
        if (equity == type(int256).min) equity += 1;
        uint256 paid = PerpLogic.capLiqFee(nominal, equity);
        int256 remainingWithReward = equity - int256(paid);
        uint256 badWithReward = remainingWithReward >= 0 ? 0 : uint256(-remainingWithReward);
        uint256 badWithoutReward = equity >= 0 ? 0 : uint256(-equity);
        assertLe(badWithReward, badWithoutReward);
        assertLe(paid, nominal);
        if (equity <= 0) assertEq(paid, 0);
        else assertLe(paid, uint256(equity));
    }
}
