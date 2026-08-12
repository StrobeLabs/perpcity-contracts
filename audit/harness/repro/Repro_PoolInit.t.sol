// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../../test/Base.sol";
import {Perp} from "../../../src/Perp.sol";
import {LibClone} from "@solady/src/utils/LibClone.sol";
import {IPerpGuardHook} from "../../../src/interfaces/IPerpGuardHook.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";
import {IPricing} from "../../../src/interfaces/modules/IPricing.sol";
import {IFunding} from "../../../src/interfaces/modules/IFunding.sol";
import {IFees} from "../../../src/interfaces/modules/IFees.sol";
import {IMarginRatios} from "../../../src/interfaces/modules/IMarginRatios.sol";
import {IPriceImpact} from "../../../src/interfaces/modules/IPriceImpact.sol";
import {TICK_SPACING, MIN_SQRT_PRICE_X96} from "../../../src/libraries/Constants.sol";
import "../../../src/libraries/Structs.sol";

/// Reproduction harness for the permissionless pool-initialization region.
///
/// rd1-M-12 (Medium): "Predicted UniV4 Pools Can Be Pre-Initialized".
///
/// `PerpFactory.createPerp` derives the accounting-token clone addresses deterministically from
/// (msg.sender, salt) and builds the UniV4 `PoolKey` from them. Because caller and salt are visible in a
/// pending `createPerp` tx, an attacker can compute the exact future `PoolKey` and call
/// `POOL_MANAGER.initialize(predictedKey, ...)` first. The factory's later `initialize` then reverts
/// `PoolAlreadyInitialized`, permanently bricking that (creator, salt) market.
///
/// FIX: `PerpGuardHook.beforeInitialize` (enabled via the BEFORE_INITIALIZE hook-address flag) restricts pool
/// initialization to `PERP_FACTORY`. This test asserts the FIXED behaviour: the attacker's pre-init reverts
/// and the legitimate factory creation still succeeds.
///
/// Flip: reverting the fix (drop `beforeInitialize` + the hook-address BEFORE_INITIALIZE flag, i.e. hook at
/// 0x0aa0) makes `_attackerPreInit` succeed and `_legitimateCreate` revert `PoolAlreadyInitialized` — the
/// bricking the finding describes. Verified both ways.
contract Repro_PoolInit is Base {
    address internal attacker = makeAddr("frontRunAttacker");
    address internal creator = makeAddr("marketCreator");
    bytes32 internal constant MARKET_SALT = keccak256("victim-market");

    /// Recompute the exact PoolKey that `createPerp(creator, ..., MARKET_SALT)` will use, from public data.
    function _predictedPoolKey() internal view returns (PoolKey memory key) {
        bytes32 baseSalt = keccak256(abi.encode(creator, MARKET_SALT));
        address impl = address(accountingTokenImplementation);
        address deployer = address(perpFactory);
        address c0 = LibClone.predictDeterministicAddress(impl, keccak256(abi.encode(baseSalt, uint256(0))), deployer);
        address c1 = LibClone.predictDeterministicAddress(impl, keccak256(abi.encode(baseSalt, uint256(1))), deployer);
        if (c0 > c1) (c0, c1) = (c1, c0);
        key = PoolKey({
            currency0: Currency.wrap(c0),
            currency1: Currency.wrap(c1),
            fee: 0,
            tickSpacing: TICK_SPACING,
            hooks: IHooks(TEST_PERP_GUARD_HOOK)
        });
    }

    function _legitimateCreate(IBeacon beacon) internal returns (Perp perp) {
        Modules memory modules_ = Modules({
            beacon: beacon,
            fees: IFees(address(fees)),
            funding: IFunding(address(funding)),
            marginRatios: IMarginRatios(address(marginRatios)),
            priceImpact: IPriceImpact(address(priceImpact)),
            pricing: IPricing(address(pricing))
        });
        vm.prank(creator);
        perp = Perp(
            perpFactory.createPerp(
                FEE_RECIPIENT, MARKET_NAME, MARKET_SYMBOL, MARKET_TOKEN_URI, modules_, EMA_WINDOW, MARKET_SALT
            )
        );
    }

    /// rd1-M-12: with the fix, a third party cannot pre-initialize the predicted pool, and the legitimate
    /// factory creation of that same (creator, salt) market still succeeds.
    function test_rd1_M_12_preInitByAttackerIsBlocked() public {
        IBeacon beacon = deployAndRegisterBeacon();
        PoolKey memory key = _predictedPoolKey();

        // Attacker tries to front-run and brick the predicted market. The guard hook's beforeInitialize
        // rejects any initializer other than the factory; the PoolManager bubbles that revert up wrapped as
        // an ERC-7751 WrappedError whose `reason` is the hook's UnauthorizedPoolAction.
        vm.prank(attacker);
        vm.expectRevert(
            abi.encodeWithSelector(
                CustomRevert.WrappedError.selector,
                TEST_PERP_GUARD_HOOK,
                IHooks.beforeInitialize.selector,
                abi.encodeWithSelector(IPerpGuardHook.UnauthorizedPoolAction.selector),
                abi.encodeWithSelector(Hooks.HookCallFailed.selector)
            )
        );
        poolManager.initialize(key, uint160(MIN_SQRT_PRICE_X96));

        // The legitimate market is created unbricked, at exactly the pool the attacker targeted.
        Perp perp = _legitimateCreate(beacon);
        assertEq(PoolId.unwrap(perp.POOL_ID()), PoolId.unwrap(key.toId()), "factory used the predicted pool key");
    }
}
