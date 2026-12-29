// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { Test } from "forge-std/Test.sol";
import { Fees } from "src/modules/Fees.sol";
import { Funding } from "src/modules/Funding.sol";
import { MarginRatios } from "src/modules/MarginRatios.sol";
import { PriceImpact } from "src/modules/PriceImpact.sol";
import { Pricing } from "src/modules/Pricing.sol";
import { DeployFees } from "./../../../script/modules/DeployFees.s.sol";
import { DeployFunding } from "./../../../script/modules/DeployFunding.s.sol";
import { DeployMarginRatios } from "./../../../script/modules/DeployMarginRatios.s.sol";
import { DeployPriceImpact } from "./../../../script/modules/DeployPriceImpact.s.sol";
import { DeployPricing } from "./../../../script/modules/DeployPricing.s.sol";

/// @dev Every input differs from the others of its type, so passing two of them in the wrong order fails.
contract DeployModulesTest is Test {
    address internal owner = makeAddr("owner");

    function setUp() public {
        vm.setEnv("OWNER", vm.toString(owner));
    }

    function test_deployFees_ForwardsInputs() public {
        Fees fees = (new DeployFees())
            .run({
                cFee: 100,
                insFee: 200,
                lpFeeConfig: Fees.LpFeeConfig({
                    startFee: 5000,
                    targetFee: 2500,
                    liquidityDecay: 15_000_000,
                    volatilityScaler: 300_000,
                    maxFeeMultiplier: 2_000_000
                }),
                targetUtilization: 0.8e18,
                slopeBeforeTarget: 0.0004e18,
                slopeAfterTarget: 0.0734e18,
                liqFee: 10_000
            });

        assertEq(fees.owner(), owner);
        assertEq(fees.cFee(), 100);
        assertEq(fees.insFee(), 200);
        (uint24 startFee, uint24 targetFee, uint128 liquidityDecay, uint24 volatilityScaler, uint24 maxFeeMultiplier) =
            fees.lpFeeConfig();
        assertEq(startFee, 5000);
        assertEq(targetFee, 2500);
        assertEq(liquidityDecay, 15_000_000);
        assertEq(volatilityScaler, 300_000);
        assertEq(maxFeeMultiplier, 2_000_000);
        assertEq(fees.targetUtilization(), 0.8e18);
        assertEq(fees.slopeBeforeTarget(), 0.0004e18);
        assertEq(fees.slopeAfterTarget(), 0.0734e18);
        assertEq(fees.liqFee(), 10_000);
    }

    function test_deployFunding_ForwardsInputs() public {
        Funding funding = (new DeployFunding()).run({ maxFundingPerDayPercent: 0.05e18, fundingRateMultiplier: 1e18 });

        assertEq(funding.owner(), owner);
        assertEq(funding.maxFundingPerDayPercent(), 0.05e18);
        assertEq(funding.fundingRateMultiplier(), 1e18);
    }

    function test_deployMarginRatios_ForwardsInputs() public {
        MarginRatios marginRatios = (new DeployMarginRatios())
            .run({
                updateDelay: 2 days,
                makerRatios: MarginRatios.Ratios({ init: 1_000_000, liq: 900_000, backstop: 800_000 }),
                takerRatios: MarginRatios.Ratios({ init: 200_000, liq: 140_000, backstop: 80_000 })
            });

        assertEq(marginRatios.owner(), owner);
        assertEq(marginRatios.UPDATE_DELAY(), 2 days);
        (uint24 init, uint24 liq, uint24 backstop) = marginRatios.makerMarginRatios();
        assertEq(init, 1_000_000);
        assertEq(liq, 900_000);
        assertEq(backstop, 800_000);
        (init, liq, backstop) = marginRatios.takerMarginRatios();
        assertEq(init, 200_000);
        assertEq(liq, 140_000);
        assertEq(backstop, 80_000);
    }

    function test_deployPriceImpact_ForwardsInputs() public {
        PriceImpact priceImpact = (new DeployPriceImpact()).run({ priceImpactBound: 0.025e18 });

        assertEq(priceImpact.owner(), owner);
        assertEq(priceImpact.priceImpactBound(), 0.025e18);
    }

    function test_deployPricing_ForwardsInputs() public {
        Pricing pricing = (new DeployPricing()).run({ maxPremiumRatio: 0.02e18 });

        assertEq(pricing.owner(), owner);
        assertEq(pricing.maxPremiumRatio(), 0.02e18);
    }
}
