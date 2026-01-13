// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerpManager} from "../src/interfaces/IPerpManager.sol";
import {MAX_SQRT_PRICE_X96, MIN_SQRT_PRICE_X96, TICK_SPACING, TWAVG_WINDOW} from "../src/libraries/Constants.sol";
import {PerpManagerTestBase} from "./base/PerpManagerTestBase.sol";
import {ERC20} from "@solady/src/tokens/ERC20.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

contract CreatePerpTest is PerpManagerTestBase {
    function testFuzz_CreatePerp(DeployBeaconInputs memory beaconInputs, CreatePerpInputs memory perpInputs) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(beacon);

        uint160 expectedSqrtPriceX96 =
            uint160(bound(perpInputs.startingSqrtPriceX96, MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96));
        uint256 perpManagerBalanceBefore = usdc.balanceOf(address(perpManager));

        PoolId perpId = createPerp(perpInputs, beacon);

        // check pool state
        (uint160 sqrtPriceX96, int24 tick, uint24 protocolFee, uint24 lpFee) = slot0(perpId);

        assertEq(sqrtPriceX96, expectedSqrtPriceX96);
        assertEq(tick, TickMath.getTickAtSqrtPrice(expectedSqrtPriceX96));
        assertEq(protocolFee, 0);
        assertEq(lpFee, 0);

        // check stored perp config
        IPerpManager.PerpConfig memory cfg = config(perpId);
        PoolKey memory key = cfg.key;

        assertEq(key.fee, 0);
        assertEq(key.tickSpacing, TICK_SPACING);
        assertEq(address(key.hooks), address(0));
        assertEq(cfg.creator, perpInputs.caller);
        assertEq(cfg.beacon, beacon);
        assertEq(address(cfg.fees), address(fees));
        assertEq(address(cfg.marginRatios), address(marginRatios));
        assertEq(address(cfg.lockupPeriod), address(lockup));
        assertEq(address(cfg.sqrtPriceImpactLimit), address(sqrtPriceImpactLimit));

        // check perp state
        uint256 twAvgSqrtPriceX96 = perpManager.timeWeightedAvgSqrtPriceX96(perpId, TWAVG_WINDOW);
        int256 fundingPerSecondX96 = perpManager.fundingPerSecondX96(perpId);
        uint256 utilFeePerSecX96 = perpManager.utilFeePerSecX96(perpId);
        uint256 insurance = perpManager.insurance(perpId);
        (uint128 longOI, uint128 shortOI) = perpManager.takerOpenInterest(perpId);

        assertEq(twAvgSqrtPriceX96, expectedSqrtPriceX96);
        assertEq(fundingPerSecondX96, 0);
        assertEq(utilFeePerSecX96, 0);
        assertEq(insurance, 0);
        assertEq(longOI, 0);
        assertEq(shortOI, 0);

        // check balances
        uint256 perpManagerBalanceAfter = usdc.balanceOf(address(perpManager));
        uint256 vaultBalance = usdc.balanceOf(address(cfg.vault));
        ERC20 currency0 = ERC20(Currency.unwrap(key.currency0));
        ERC20 currency1 = ERC20(Currency.unwrap(key.currency1));
        uint256 currency0Supply = currency0.totalSupply();
        uint256 currency1Supply = currency1.totalSupply();
        uint256 poolManagerCurrency0Balance = currency0.balanceOf(address(poolManager));
        uint256 poolManagerCurrency1Balance = currency1.balanceOf(address(poolManager));
        uint256 perpManagerERC6909Currency0Balance = poolManager.balanceOf(address(perpManager), key.currency0.toId());
        uint256 perpManagerERC6909Currency1Balance = poolManager.balanceOf(address(perpManager), key.currency1.toId());

        assertEq(perpManagerBalanceAfter, perpManagerBalanceBefore);
        assertEq(vaultBalance, 0);
        assertEq(poolManagerCurrency0Balance, currency0Supply);
        assertEq(poolManagerCurrency1Balance, currency1Supply);
        assertEq(perpManagerERC6909Currency0Balance, currency0Supply);
        assertEq(perpManagerERC6909Currency1Balance, currency1Supply);
    }

    function testFuzz_CreatePerp_Reverts_BeaconNotRegistered(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs
    ) public {
        vm.assume(perpInputs.caller != address(0));

        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(
            RegisterBeaconAndModulesInputs({
                beacon: address(0), // don't register beacon
                registerFees: true,
                registerMarginRatios: true,
                registerLockup: true,
                registerSqrtPriceImpactLimit: true
            })
        );

        perpInputs.startingSqrtPriceX96 =
            uint160(bound(perpInputs.startingSqrtPriceX96, MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96));

        vm.expectRevert(IPerpManager.BeaconNotRegistered.selector);

        vm.prank(perpInputs.caller);
        perpManager.createPerp(
            IPerpManager.CreatePerpParams({
                beacon: beacon,
                fees: fees,
                marginRatios: marginRatios,
                lockupPeriod: lockup,
                sqrtPriceImpactLimit: sqrtPriceImpactLimit,
                startingSqrtPriceX96: perpInputs.startingSqrtPriceX96
            })
        );
    }

    function testFuzz_CreatePerp_Reverts_FeesNotRegistered(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs
    ) public {
        vm.assume(perpInputs.caller != address(0));

        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(
            RegisterBeaconAndModulesInputs({
                beacon: beacon,
                registerFees: false,
                registerMarginRatios: true,
                registerLockup: true,
                registerSqrtPriceImpactLimit: true
            })
        );

        perpInputs.startingSqrtPriceX96 =
            uint160(bound(perpInputs.startingSqrtPriceX96, MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96));

        vm.expectRevert(IPerpManager.FeesNotRegistered.selector);

        vm.prank(perpInputs.caller);
        perpManager.createPerp(
            IPerpManager.CreatePerpParams({
                beacon: beacon,
                fees: fees,
                marginRatios: marginRatios,
                lockupPeriod: lockup,
                sqrtPriceImpactLimit: sqrtPriceImpactLimit,
                startingSqrtPriceX96: perpInputs.startingSqrtPriceX96
            })
        );
    }

    function testFuzz_CreatePerp_Reverts_MarginRatiosNotRegistered(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs
    ) public {
        vm.assume(perpInputs.caller != address(0));

        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(
            RegisterBeaconAndModulesInputs({
                beacon: beacon,
                registerFees: true,
                registerMarginRatios: false,
                registerLockup: true,
                registerSqrtPriceImpactLimit: true
            })
        );

        perpInputs.startingSqrtPriceX96 =
            uint160(bound(perpInputs.startingSqrtPriceX96, MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96));

        vm.expectRevert(IPerpManager.MarginRatiosNotRegistered.selector);

        vm.prank(perpInputs.caller);
        perpManager.createPerp(
            IPerpManager.CreatePerpParams({
                beacon: beacon,
                fees: fees,
                marginRatios: marginRatios,
                lockupPeriod: lockup,
                sqrtPriceImpactLimit: sqrtPriceImpactLimit,
                startingSqrtPriceX96: perpInputs.startingSqrtPriceX96
            })
        );
    }

    function testFuzz_CreatePerp_Reverts_LockupPeriodNotRegistered(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(
            RegisterBeaconAndModulesInputs({
                beacon: beacon,
                registerFees: true,
                registerMarginRatios: true,
                registerLockup: false,
                registerSqrtPriceImpactLimit: true
            })
        );

        vm.assume(perpInputs.caller != address(0));
        perpInputs.startingSqrtPriceX96 =
            uint160(bound(perpInputs.startingSqrtPriceX96, MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96));

        vm.expectRevert(IPerpManager.LockupPeriodNotRegistered.selector);

        vm.prank(perpInputs.caller);
        perpManager.createPerp(
            IPerpManager.CreatePerpParams({
                beacon: beacon,
                fees: fees,
                marginRatios: marginRatios,
                lockupPeriod: lockup,
                sqrtPriceImpactLimit: sqrtPriceImpactLimit,
                startingSqrtPriceX96: perpInputs.startingSqrtPriceX96
            })
        );
    }

    function testFuzz_CreatePerp_Reverts_SqrtPriceImpactLimitNotRegistered(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(
            RegisterBeaconAndModulesInputs({
                beacon: beacon,
                registerFees: true,
                registerMarginRatios: true,
                registerLockup: true,
                registerSqrtPriceImpactLimit: false
            })
        );

        vm.assume(perpInputs.caller != address(0));
        perpInputs.startingSqrtPriceX96 =
            uint160(bound(perpInputs.startingSqrtPriceX96, MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96));

        vm.expectRevert(IPerpManager.SqrtPriceImpactLimitNotRegistered.selector);

        vm.prank(perpInputs.caller);
        perpManager.createPerp(
            IPerpManager.CreatePerpParams({
                beacon: beacon,
                fees: fees,
                marginRatios: marginRatios,
                lockupPeriod: lockup,
                sqrtPriceImpactLimit: sqrtPriceImpactLimit,
                startingSqrtPriceX96: perpInputs.startingSqrtPriceX96
            })
        );
    }

    function testFuzz_CreatePerp_Reverts_StartingSqrtPriceTooLow(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(
            RegisterBeaconAndModulesInputs({
                beacon: beacon,
                registerFees: true,
                registerMarginRatios: true,
                registerLockup: true,
                registerSqrtPriceImpactLimit: true
            })
        );

        vm.assume(perpInputs.caller != address(0));
        perpInputs.startingSqrtPriceX96 = uint160(bound(perpInputs.startingSqrtPriceX96, 0, MIN_SQRT_PRICE_X96 - 1));

        vm.expectRevert(IPerpManager.StartingSqrtPriceTooLow.selector);

        vm.prank(perpInputs.caller);
        perpManager.createPerp(
            IPerpManager.CreatePerpParams({
                beacon: beacon,
                fees: fees,
                marginRatios: marginRatios,
                lockupPeriod: lockup,
                sqrtPriceImpactLimit: sqrtPriceImpactLimit,
                startingSqrtPriceX96: perpInputs.startingSqrtPriceX96
            })
        );
    }

    function testFuzz_CreatePerp_Reverts_StartingSqrtPriceTooHigh(
        DeployBeaconInputs memory beaconInputs,
        CreatePerpInputs memory perpInputs
    ) public {
        address beacon = deployBeacon(beaconInputs);
        registerBeaconAndModules(
            RegisterBeaconAndModulesInputs({
                beacon: beacon,
                registerFees: true,
                registerMarginRatios: true,
                registerLockup: true,
                registerSqrtPriceImpactLimit: true
            })
        );

        vm.assume(perpInputs.caller != address(0));
        perpInputs.startingSqrtPriceX96 =
            uint160(bound(perpInputs.startingSqrtPriceX96, MAX_SQRT_PRICE_X96 + 1, type(uint160).max));

        vm.expectRevert(IPerpManager.StartingSqrtPriceTooHigh.selector);

        vm.prank(perpInputs.caller);
        perpManager.createPerp(
            IPerpManager.CreatePerpParams({
                beacon: beacon,
                fees: fees,
                marginRatios: marginRatios,
                lockupPeriod: lockup,
                sqrtPriceImpactLimit: sqrtPriceImpactLimit,
                startingSqrtPriceX96: perpInputs.startingSqrtPriceX96
            })
        );
    }
}
