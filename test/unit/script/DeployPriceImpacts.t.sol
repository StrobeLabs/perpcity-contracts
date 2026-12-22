// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { Test } from "forge-std/Test.sol";
import { PriceImpact } from "src/modules/PriceImpact.sol";
import { DeployPriceImpacts } from "./../../../script/DeployPriceImpacts.s.sol";

contract DeployPriceImpactsTest is Test {
    function test_deployPriceImpacts_DeploysBoundTiers() public {
        address owner = makeAddr("owner");
        vm.setEnv("OWNER", vm.toString(owner));

        (
            PriceImpact bound100Bps,
            PriceImpact bound250Bps,
            PriceImpact bound300Bps,
            PriceImpact bound400Bps,
            PriceImpact bound600Bps,
            PriceImpact bound800Bps
        ) = (new DeployPriceImpacts()).run();

        _assertModule(bound100Bps, owner, 10_000_000_000_000_000);
        _assertModule(bound250Bps, owner, 25_000_000_000_000_000);
        _assertModule(bound300Bps, owner, 30_000_000_000_000_000);
        _assertModule(bound400Bps, owner, 40_000_000_000_000_000);
        _assertModule(bound600Bps, owner, 60_000_000_000_000_000);
        _assertModule(bound800Bps, owner, 80_000_000_000_000_000);
    }

    function _assertModule(PriceImpact module, address owner, uint256 bound) internal view {
        assertEq(module.owner(), owner);
        assertEq(module.priceImpactBound(), bound);
    }
}
