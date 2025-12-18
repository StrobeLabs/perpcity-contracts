// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerpManager} from "../src/interfaces/IPerpManager.sol";

import {IBeacon} from "../src/interfaces/beacons/IBeacon.sol";
import {MAX_SQRT_PRICE_X96, MIN_SQRT_PRICE_X96, TICK_SPACING, TWAVG_WINDOW} from "../src/libraries/Constants.sol";
import {PerpManagerTestBase} from "./base/PerpManagerTestBase.sol";

import {ERC20} from "@solady/src/tokens/ERC20.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {console2} from "forge-std/console2.sol";

contract CreatePerpTest is PerpManagerTestBase {
    /// @dev beacon and modules are always registered in this test
    /// @dev startingSqrtPriceX96 is bounded from 0 - 2*MAX_SQRT_PRICE_X96
    function testFuzz_CreatePerp(uint160 startingSqrtPriceX96) public {
        address perpMgrAddr = address(perpManager);
        address poolMgrAddr = address(poolManager);
        startingSqrtPriceX96 = uint160(bound(startingSqrtPriceX96, 0, 2 * MAX_SQRT_PRICE_X96));

        (address beacon,) = environment(
            Environment({
                initialBeaconIndexX96: vm.randomUint(),
                initialBeaconCardinalityCap: uint16(vm.randomUint(0, type(uint16).max)),
                registerBeacon: true,
                registerFees: true,
                registerMarginRatios: true,
                registerLockup: true,
                registerSqrtPriceImpactLimit: true,
                createPerp: false,
                perpCreator: address(0),
                startingSqrtPriceX96: 0
            })
        );

        address caller = vm.randomAddress();
        uint256 perpManagerBalanceBefore = usdc.balanceOf(perpMgrAddr);

        bool startingSqrtPriceTooLow = startingSqrtPriceX96 < MIN_SQRT_PRICE_X96;
        bool startingSqrtPriceTooHigh = startingSqrtPriceX96 > MAX_SQRT_PRICE_X96;

        if (startingSqrtPriceTooLow) vm.expectRevert(IPerpManager.StartingSqrtPriceTooLow.selector);
        else if (startingSqrtPriceTooHigh) vm.expectRevert(IPerpManager.StartingSqrtPriceTooHigh.selector);

        vm.prank(caller);
        PoolId perpId = perpManager.createPerp(
            IPerpManager.CreatePerpParams({
                beacon: beacon,
                fees: fees,
                marginRatios: marginRatios,
                lockupPeriod: lockup,
                sqrtPriceImpactLimit: sqrtPriceImpactLimit,
                startingSqrtPriceX96: startingSqrtPriceX96
            })
        );

        if (!startingSqrtPriceTooLow && !startingSqrtPriceTooHigh) {
            console2.log("success");
            // check pool state
            (uint160 sqrtPriceX96, int24 tick, uint24 protocolFee, uint24 lpFee) = slot0(perpId);

            assertEq(sqrtPriceX96, startingSqrtPriceX96);
            assertEq(tick, TickMath.getTickAtSqrtPrice(startingSqrtPriceX96));
            assertEq(protocolFee, 0);
            assertEq(lpFee, 0);

            // check stored perp config
            IPerpManager.PerpConfig memory cfg = config(perpId);
            PoolKey memory key = cfg.key;

            assertEq(key.fee, 0);
            assertEq(key.tickSpacing, TICK_SPACING);
            assertEq(address(key.hooks), address(0));
            assertEq(cfg.creator, caller);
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

            assertEq(twAvgSqrtPriceX96, startingSqrtPriceX96);
            assertEq(fundingPerSecondX96, 0);
            assertEq(utilFeePerSecX96, 0);
            assertEq(insurance, 0);
            assertEq(longOI, 0);
            assertEq(shortOI, 0);

            // check balances
            uint256 perpManagerBalanceAfter = usdc.balanceOf(perpMgrAddr);
            uint256 vaultBalance = usdc.balanceOf(address(cfg.vault));
            ERC20 currency0 = ERC20(Currency.unwrap(key.currency0));
            ERC20 currency1 = ERC20(Currency.unwrap(key.currency1));
            uint256 currency0Supply = currency0.totalSupply();
            uint256 currency1Supply = currency1.totalSupply();
            uint256 poolManagerCurrency0Balance = currency0.balanceOf(poolMgrAddr);
            uint256 poolManagerCurrency1Balance = currency1.balanceOf(poolMgrAddr);
            uint256 perpManagerERC6909Currency0Balance = poolManager.balanceOf(perpMgrAddr, key.currency0.toId());
            uint256 perpManagerERC6909Currency1Balance = poolManager.balanceOf(perpMgrAddr, key.currency1.toId());

            assertEq(perpManagerBalanceAfter, perpManagerBalanceBefore);
            assertEq(vaultBalance, 0);
            assertEq(poolManagerCurrency0Balance, currency0Supply);
            assertEq(poolManagerCurrency1Balance, currency1Supply);
            assertEq(perpManagerERC6909Currency0Balance, currency0Supply);
            assertEq(perpManagerERC6909Currency1Balance, currency1Supply);
        }
    }

    function test_CreatePerp_Reverts_BeaconNotRegistered() public {
        (address beacon,) = environment(
            Environment({
                initialBeaconIndexX96: vm.randomUint(),
                initialBeaconCardinalityCap: uint16(vm.randomUint(0, type(uint16).max)),
                registerBeacon: false,
                registerFees: true,
                registerMarginRatios: true,
                registerLockup: true,
                registerSqrtPriceImpactLimit: true,
                createPerp: false,
                perpCreator: address(0),
                startingSqrtPriceX96: 0
            })
        );

        address caller = vm.randomAddress();
        uint160 startingSqrtPriceX96 = uint160(vm.randomUint(MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96));

        vm.expectRevert(IPerpManager.BeaconNotRegistered.selector);

        vm.prank(caller);
        perpManager.createPerp(
            IPerpManager.CreatePerpParams({
                beacon: beacon,
                fees: fees,
                marginRatios: marginRatios,
                lockupPeriod: lockup,
                sqrtPriceImpactLimit: sqrtPriceImpactLimit,
                startingSqrtPriceX96: startingSqrtPriceX96
            })
        );
    }

    function test_CreatePerp_Reverts_FeesNotRegistered() public {
        (address beacon,) = environment(
            Environment({
                initialBeaconIndexX96: vm.randomUint(),
                initialBeaconCardinalityCap: uint16(vm.randomUint(0, type(uint16).max)),
                registerBeacon: true,
                registerFees: false,
                registerMarginRatios: true,
                registerLockup: true,
                registerSqrtPriceImpactLimit: true,
                createPerp: false,
                perpCreator: address(0),
                startingSqrtPriceX96: 0
            })
        );

        address caller = vm.randomAddress();
        uint160 startingSqrtPriceX96 = uint160(vm.randomUint(MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96));

        vm.expectRevert(IPerpManager.FeesNotRegistered.selector);

        vm.prank(caller);
        perpManager.createPerp(
            IPerpManager.CreatePerpParams({
                beacon: beacon,
                fees: fees,
                marginRatios: marginRatios,
                lockupPeriod: lockup,
                sqrtPriceImpactLimit: sqrtPriceImpactLimit,
                startingSqrtPriceX96: startingSqrtPriceX96
            })
        );
    }

    function test_CreatePerp_Reverts_MarginRatiosNotRegistered() public {
        (address beacon,) = environment(
            Environment({
                initialBeaconIndexX96: vm.randomUint(),
                initialBeaconCardinalityCap: uint16(vm.randomUint(0, type(uint16).max)),
                registerBeacon: true,
                registerFees: true,
                registerMarginRatios: false,
                registerLockup: true,
                registerSqrtPriceImpactLimit: true,
                createPerp: false,
                perpCreator: address(0),
                startingSqrtPriceX96: 0
            })
        );

        address caller = vm.randomAddress();
        uint160 startingSqrtPriceX96 = uint160(vm.randomUint(MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96));

        vm.expectRevert(IPerpManager.MarginRatiosNotRegistered.selector);

        vm.prank(caller);
        perpManager.createPerp(
            IPerpManager.CreatePerpParams({
                beacon: beacon,
                fees: fees,
                marginRatios: marginRatios,
                lockupPeriod: lockup,
                sqrtPriceImpactLimit: sqrtPriceImpactLimit,
                startingSqrtPriceX96: startingSqrtPriceX96
            })
        );
    }

    function test_CreatePerp_Reverts_LockupPeriodNotRegistered() public {
        (address beacon,) = environment(
            Environment({
                initialBeaconIndexX96: vm.randomUint(),
                initialBeaconCardinalityCap: uint16(vm.randomUint(0, type(uint16).max)),
                registerBeacon: true,
                registerFees: true,
                registerMarginRatios: true,
                registerLockup: false,
                registerSqrtPriceImpactLimit: true,
                createPerp: false,
                perpCreator: address(0),
                startingSqrtPriceX96: 0
            })
        );

        address caller = vm.randomAddress();
        uint160 startingSqrtPriceX96 = uint160(vm.randomUint(MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96));

        vm.expectRevert(IPerpManager.LockupPeriodNotRegistered.selector);

        vm.prank(caller);
        perpManager.createPerp(
            IPerpManager.CreatePerpParams({
                beacon: beacon,
                fees: fees,
                marginRatios: marginRatios,
                lockupPeriod: lockup,
                sqrtPriceImpactLimit: sqrtPriceImpactLimit,
                startingSqrtPriceX96: startingSqrtPriceX96
            })
        );
    }

    function test_CreatePerp_Reverts_SqrtPriceImpactLimitNotRegistered() public {
        (address beacon,) = environment(
            Environment({
                initialBeaconIndexX96: vm.randomUint(),
                initialBeaconCardinalityCap: uint16(vm.randomUint(0, type(uint16).max)),
                registerBeacon: true,
                registerFees: true,
                registerMarginRatios: true,
                registerLockup: true,
                registerSqrtPriceImpactLimit: false,
                createPerp: false,
                perpCreator: address(0),
                startingSqrtPriceX96: 0
            })
        );

        address caller = vm.randomAddress();
        uint160 startingSqrtPriceX96 = uint160(vm.randomUint(MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96));

        vm.expectRevert(IPerpManager.SqrtPriceImpactLimitNotRegistered.selector);

        vm.prank(caller);
        perpManager.createPerp(
            IPerpManager.CreatePerpParams({
                beacon: beacon,
                fees: fees,
                marginRatios: marginRatios,
                lockupPeriod: lockup,
                sqrtPriceImpactLimit: sqrtPriceImpactLimit,
                startingSqrtPriceX96: startingSqrtPriceX96
            })
        );
    }

    function test_CreatePerp_Reverts_StartingSqrtPriceTooLow() public {
        (address beacon,) = environment(
            Environment({
                initialBeaconIndexX96: vm.randomUint(),
                initialBeaconCardinalityCap: uint16(vm.randomUint(0, type(uint16).max)),
                registerBeacon: true,
                registerFees: true,
                registerMarginRatios: true,
                registerLockup: true,
                registerSqrtPriceImpactLimit: true,
                createPerp: false,
                perpCreator: address(0),
                startingSqrtPriceX96: 0
            })
        );

        address caller = vm.randomAddress();
        uint160 startingSqrtPriceX96 = uint160(vm.randomUint(0, MIN_SQRT_PRICE_X96 - 1));

        vm.expectRevert(IPerpManager.StartingSqrtPriceTooLow.selector);

        vm.prank(caller);
        perpManager.createPerp(
            IPerpManager.CreatePerpParams({
                beacon: beacon,
                fees: fees,
                marginRatios: marginRatios,
                lockupPeriod: lockup,
                sqrtPriceImpactLimit: sqrtPriceImpactLimit,
                startingSqrtPriceX96: startingSqrtPriceX96
            })
        );
    }

    function test_CreatePerp_Reverts_StartingSqrtPriceTooHigh() public {
        (address beacon,) = environment(
            Environment({
                initialBeaconIndexX96: vm.randomUint(),
                initialBeaconCardinalityCap: uint16(vm.randomUint(0, type(uint16).max)),
                registerBeacon: true,
                registerFees: true,
                registerMarginRatios: true,
                registerLockup: true,
                registerSqrtPriceImpactLimit: true,
                createPerp: false,
                perpCreator: address(0),
                startingSqrtPriceX96: 0
            })
        );

        address caller = vm.randomAddress();
        uint160 startingSqrtPriceX96 = uint160(vm.randomUint(MAX_SQRT_PRICE_X96 + 1, type(uint160).max));

        vm.expectRevert(IPerpManager.StartingSqrtPriceTooHigh.selector);

        vm.prank(caller);
        perpManager.createPerp(
            IPerpManager.CreatePerpParams({
                beacon: beacon,
                fees: fees,
                marginRatios: marginRatios,
                lockupPeriod: lockup,
                sqrtPriceImpactLimit: sqrtPriceImpactLimit,
                startingSqrtPriceX96: startingSqrtPriceX96
            })
        );
    }
}
