// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { Test } from "forge-std/Test.sol";
import { PricePair } from "src/libraries/Structs.sol";
import { Fees } from "src/modules/Fees.sol";
import { DeployVolatilityFees } from "./../../../script/DeployVolatilityFees.s.sol";

contract DeployVolatilityFeesTest is Test {
    function test_deployVolatilityFees_DeploysFeeTiers() public {
        address owner = makeAddr("owner");
        vm.setEnv("OWNER", vm.toString(owner));

        (Fees lpFee25Bps, Fees lpFee50Bps) = (new DeployVolatilityFees()).run();

        _assertModule(lpFee25Bps, owner, 2500, 0.015e18);
        _assertModule(lpFee50Bps, owner, 5000, 0.03e18);
    }

    /// @dev Checks the owner, the 1% liquidation fee, daily utilization fees of 0.032% at the 80% kink and
    /// `maxUtilFee` at full utilization, a worst-case swap fee with a 2x volatility allowance, and swap-fee quotes
    /// with no insurance fee whose LP fee is `lpFee` at the EMA and twice that with a spot 100% above it, from an
    /// empty pool to maximum liquidity.
    function _assertModule(Fees module, address owner, uint24 lpFee, uint64 maxUtilFee) internal view {
        assertEq(module.owner(), owner);
        assertEq(module.liqFee(), 10_000);
        assertEq(module.maxSwapFee(), 100 + 2 * uint256(lpFee));

        (uint64 kinkUtilFee, uint64 fullUtilFee) = module.utilFees(0.8e6, 1e6);
        assertEq(kinkUtilFee, 0.00032e18);
        assertEq(fullUtilFee, maxUtilFee);

        PricePair memory ema = PricePair({ ammPrice: 1e18, index: 1e18 });
        PricePair[2] memory spots = [ema, PricePair({ ammPrice: 2e18, index: 1e18 })];
        uint128[2] memory liquidities = [uint128(0), type(uint128).max];
        for (uint256 i; i < liquidities.length; ++i) {
            for (uint256 j; j < spots.length; ++j) {
                (uint24 cFee, uint24 insFee, uint24 quotedLpFee) = module.fees(liquidities[i], spots[j], ema);
                assertEq(cFee, 100);
                assertEq(insFee, 0);
                assertEq(quotedLpFee, lpFee * (j + 1));
            }
        }
    }
}
