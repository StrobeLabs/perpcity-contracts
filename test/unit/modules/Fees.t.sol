// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {Fees} from "src/modules/Fees.sol";
import {PricePair} from "src/libraries/Structs.sol";

contract FeesTest is Test {
    function test_maxSwapFee_DeployCurveCapsLpAtStartTimesMultiplier() public {
        Fees fees = new Fees(
            address(this),
            100,
            1000,
            Fees.LpFeeConfig({
                startFee: 5000,
                targetFee: 100,
                liquidityDecay: 15_000_000,
                volatilityScaler: 200_000,
                maxFeeMultiplier: 1_500_000
            }),
            0.8e18,
            0.0125e18,
            0.45e18,
            5000
        );

        // 0.01% creator + 0.10% insurance + 0.50% start × 1.5 = 0.86%. Protocol fee is not included.
        assertEq(fees.maxSwapFee(), 8600);

        (,, uint24 lpFee) =
            fees.fees(type(uint128).max, PricePair({ammPrice: 1, index: 1}), PricePair({ammPrice: 1, index: 1}));
        assertLt(lpFee, 5000, "deep zero-vol book charges less than the start fee");
    }
}
