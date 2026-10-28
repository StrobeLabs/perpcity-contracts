// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { IHooks } from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { Currency } from "@uniswap/v4-core/src/types/Currency.sol";
import { PoolId } from "@uniswap/v4-core/src/types/PoolId.sol";
import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { SafeTransferLib } from "solady/src/utils/SafeTransferLib.sol";
import { AccountingToken } from "src/AccountingToken.sol";
import { IPerpFactory } from "src/interfaces/IPerpFactory.sol";
import { POOL_MANAGER, Q96, TICK_SPACING } from "src/libraries/Constants.sol";
import { WithdrawalConfig } from "src/libraries/Structs.sol";
import { Perp } from "src/Perp.sol";
import { PerpGuardHook } from "src/PerpGuardHook.sol";
import { WithdrawalController } from "src/WithdrawalController.sol";
import { PerpV2 } from "./../../mocks/PerpV2.sol";
import { PerpFactoryTestBase } from "./../../utils/PerpFactoryTestBase.sol";

contract PerpFactoryIntegrationTest is PerpFactoryTestBase {
    using SafeTransferLib for address;

    function test_createPerp_DeploysAndInitializesPerp() public {
        // Two token clones and one controller clone are created before the market proxy.
        address expectedPerp = vm.computeCreateAddress(address(perpFactory), vm.getNonce(address(perpFactory)) + 3);
        uint160 expectedSqrtPrice = uint160(FixedPointMathLib.mulSqrt(INITIAL_INDEX, Q96));
        (address expectedCurrency0, address expectedCurrency1) = _predictCurrencies(users.perpOwner);
        PoolId expectedPoolId = PoolKey(
                Currency.wrap(expectedCurrency0),
                Currency.wrap(expectedCurrency1),
                0,
                TICK_SPACING,
                IHooks(TEST_PERP_GUARD_HOOK)
            ).toId();
        vm.expectEmit(address(perpFactory));
        emit IPerpFactory.PerpCreated(
            expectedPerp,
            expectedPoolId,
            modules,
            INITIAL_INDEX,
            EMA_WINDOW,
            LATENCY,
            PROTOCOL_FEE,
            expectedSqrtPrice,
            TickMath.getTickAtSqrtPrice(expectedSqrtPrice),
            users.perpOwner
        );

        vm.prank(users.perpOwner);
        Perp newPerp = Perp(
            perpFactory.createPerp(
                users.perpOwner, address(governor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
            )
        );

        assertEq(address(newPerp), expectedPerp);

        // an ERC-1967 proxy of the factory's current implementation
        assertEq(implementationOf(address(newPerp)), perpFactory.perpImplementation());

        // params initialized
        assertEq(newPerp.owner(), users.perpOwner);
        assertEq(newPerp.governor(), address(governor));
        WithdrawalController perpController = WithdrawalController(newPerp.withdrawalController());
        assertEq(perpController.perp(), address(newPerp));
        WithdrawalConfig memory config = openWithdrawalConfig();
        (uint128 capacity, uint128 available, uint128 refill, uint48 lastUpdated) = perpController.rateLimit();
        assertEq(capacity, config.capacity);
        assertEq(available, config.capacity);
        assertEq(refill, config.refillPerSecond);
        assertEq(lastUpdated, block.timestamp);
        assertEq(perpController.challengeWindow(), config.challengeWindow);
        assertEq(perpController.nextClaimId(), 1);
        assertEq(perpController.totalReserved(), 0);
        assertEq(newPerp.emaWindow(), EMA_WINDOW);
        assertEq(newPerp.latency(), LATENCY);

        // module params initialized
        assertEq(abi.encode(newPerp.modules()), abi.encode(modules));

        // misc perp state
        assertEq(address(newPerp.protocolFeeManager()), address(protocolFeeManager));
        assertEq(newPerp.protocolFee(), PROTOCOL_FEE);
        assertEq(newPerp.nextPosId(), 1);

        // last touch timestamp
        assertEq(newPerp.rates().lastTouch, block.timestamp);

        // currency balances
        address currency0 = Currency.unwrap(newPerp.currency0());
        address currency1 = Currency.unwrap(newPerp.currency1());
        uint256 supply = AccountingToken(currency0).ACCOUNTING_TOKEN_SUPPLY();
        assertEq(currency0.totalSupply(), supply);
        assertEq(currency1.totalSupply(), supply);
        assertEq(POOL_MANAGER.balanceOf(address(newPerp), uint160(currency0)), supply);
        assertEq(POOL_MANAGER.balanceOf(address(newPerp), uint160(currency1)), supply);
        assertEq(currency0.balanceOf(address(POOL_MANAGER)), supply);
        assertEq(currency1.balanceOf(address(POOL_MANAGER)), currency1.totalSupply());

        // uniswap pool state
        PoolKey memory poolKey = newPerp.poolKey();
        assertEq(PoolId.unwrap(newPerp.poolId()), PoolId.unwrap(poolKey.toId()));
        assertEq(address(poolKey.hooks), TEST_PERP_GUARD_HOOK);
        assertEq(address(newPerp.hooks()), TEST_PERP_GUARD_HOOK);
        assertEq(PerpGuardHook(TEST_PERP_GUARD_HOOK).PERP_FACTORY(), address(perpFactory));
        assertEq(PerpGuardHook(TEST_PERP_GUARD_HOOK).perps(newPerp.poolId()), address(newPerp));
        (uint160 sqrtAmmPriceX96,,,) = StateLibrary.getSlot0(POOL_MANAGER, poolKey.toId());
        uint256 ammPriceX96 = FixedPointMathLib.fullMulDiv(sqrtAmmPriceX96, sqrtAmmPriceX96, Q96);
        assertApproxEqRel(ammPriceX96, INITIAL_INDEX, 0.0001e18); // 0.01% delta

        approveUsers(newPerp);
        uint256 posId = openMaker(newPerp, maker1Params());
        assertEq(newPerp.positionOwner(posId), users.maker1);
    }

    function test_setPerpImplementation_AppliesToNewPerpsOnly() public {
        address previous = perpFactory.perpImplementation();
        address next = address(new PerpV2());

        vm.expectEmit(address(perpFactory));
        emit IPerpFactory.PerpImplementationSet(previous, next);
        vm.prank(users.owner);
        perpFactory.setPerpImplementation(next);
        assertEq(perpFactory.perpImplementation(), next);

        Perp created = createPerp(modules);
        assertEq(implementationOf(address(perp)), previous, "deployed market keeps its implementation");
        assertEq(implementationOf(address(created)), next, "new market uses the new implementation");
        assertEq(created.owner(), users.perpOwner);
        assertEq(PerpGuardHook(TEST_PERP_GUARD_HOOK).perps(created.poolId()), address(created));
    }

    /// @dev Salts are namespaced by caller, so an attacker reusing a creator's salt cannot squat its addresses.
    function test_createPerp_SameSaltHasIndependentCallerNamespaces() public {
        Perp squatted = _createWithSalt(users.attacker);
        Perp created = _createWithSalt(users.perpOwner);
        assertNotEq(address(created), address(squatted));
        assertNotEq(Currency.unwrap(created.currency0()), Currency.unwrap(squatted.currency0()));
        assertNotEq(Currency.unwrap(created.currency1()), Currency.unwrap(squatted.currency1()));
        assertNotEq(created.withdrawalController(), squatted.withdrawalController());
    }
}
