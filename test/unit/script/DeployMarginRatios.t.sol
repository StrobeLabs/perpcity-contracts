// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { E6 } from "src/libraries/Constants.sol";
import { MarginRatios } from "src/modules/MarginRatios.sol";
import { DeployMarginRatios } from "./../../../script/DeployMarginRatios.s.sol";

contract DeployMarginRatiosTest is Test {
    // the default 10x module's taker liquidation and backstop ratios and its init - liq gap (script/Deploy.s.sol)
    uint24 internal constant DEFAULT_TAKER_LIQ_RATIO = 70_000;
    uint24 internal constant DEFAULT_TAKER_BACKSTOP_RATIO = 40_000;
    uint24 internal constant DEFAULT_TAKER_LIQ_GAP = 30_000;

    function test_deployMarginRatios_CapsTakerLeverage() public {
        address owner = makeAddr("owner");
        vm.setEnv("OWNER", vm.toString(owner));

        (MarginRatios fiveX, MarginRatios threeX, MarginRatios twoX) = (new DeployMarginRatios()).run();

        _assertTier(fiveX, owner, 5);
        _assertTier(threeX, owner, 3);
        _assertTier(twoX, owner, 2);
    }

    /// @dev Checks the production owner, delay and maker ratios, a taker initial ratio that caps leverage exactly at
    /// `leverage`, and taker ratios no less conservative than the default module's.
    function _assertTier(MarginRatios module, address owner, uint256 leverage) internal view {
        assertEq(module.owner(), owner);
        assertEq(module.UPDATE_DELAY(), 2 days);

        (uint24 makerInit, uint24 makerLiq, uint24 makerBackstop) = module.makerMarginRatios();
        assertEq(makerInit, 1_000_000);
        assertEq(makerLiq, 900_000);
        assertEq(makerBackstop, 800_000);

        (uint24 init, uint24 liq, uint24 backstop) = module.takerMarginRatios();
        assertEq(init, FixedPointMathLib.divUp(E6, leverage));
        assertGe(liq, DEFAULT_TAKER_LIQ_RATIO);
        assertGe(backstop, DEFAULT_TAKER_BACKSTOP_RATIO);
        assertGe(init - liq, DEFAULT_TAKER_LIQ_GAP);
    }
}
