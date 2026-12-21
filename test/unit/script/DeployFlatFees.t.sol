// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { Test } from "forge-std/Test.sol";
import { PricePair } from "src/libraries/Structs.sol";
import { Fees } from "src/modules/Fees.sol";
import { DeployFlatFees } from "./../../../script/DeployFlatFees.s.sol";

contract DeployFlatFeesTest is Test {
    function test_deployFlatFees_DeploysFeeTiers() public {
        address owner = makeAddr("owner");
        vm.setEnv("OWNER", vm.toString(owner));

        (Fees lpFee25Bps, Fees lpFee50Bps) = (new DeployFlatFees()).run();

        _assertModule(lpFee25Bps, owner, 2500);
        _assertModule(lpFee50Bps, owner, 5000);
    }

    /// @dev Checks the owner, the 0.5% liquidation fee, the default module's daily utilization fees (0.1% at the 80%
    /// kink, 9.1% at full utilization), a worst-case swap fee without a volatility allowance, and swap-fee quotes
    /// with the 0.1% insurance fee whose LP fee is `lpFee` both at the EMA and with a spot 100% above it, from an
    /// empty pool to maximum liquidity.
    function _assertModule(Fees module, address owner, uint24 lpFee) internal view {
        assertEq(module.owner(), owner);
        assertEq(module.liqFee(), 5000);
        assertEq(module.maxSwapFee(), 100 + 1000 + uint256(lpFee));

        (uint64 kinkUtilFee, uint64 fullUtilFee) = module.utilFees(0.8e6, 1e6);
        assertEq(kinkUtilFee, 0.001e18);
        assertEq(fullUtilFee, 0.091e18);

        PricePair memory ema = PricePair({ ammPrice: 1e18, index: 1e18 });
        PricePair[2] memory spots = [ema, PricePair({ ammPrice: 2e18, index: 1e18 })];
        uint128[2] memory liquidities = [uint128(0), type(uint128).max];
        for (uint256 i; i < liquidities.length; ++i) {
            for (uint256 j; j < spots.length; ++j) {
                (uint24 cFee, uint24 insFee, uint24 quotedLpFee) = module.fees(liquidities[i], spots[j], ema);
                assertEq(cFee, 100);
                assertEq(insFee, 1000);
                assertEq(quotedLpFee, lpFee);
            }
        }
    }
}
