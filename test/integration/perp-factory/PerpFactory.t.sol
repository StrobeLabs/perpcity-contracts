// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { SafeCastLib } from "solady/src/utils/SafeCastLib.sol";

import { IHooks } from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { Currency } from "@uniswap/v4-core/src/types/Currency.sol";
import { PoolId } from "@uniswap/v4-core/src/types/PoolId.sol";
import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { LibClone } from "solady/src/utils/LibClone.sol";
import { SafeTransferLib } from "solady/src/utils/SafeTransferLib.sol";
import { AccountingToken } from "src/AccountingToken.sol";
import { IPerp } from "src/interfaces/IPerp.sol";
import { IPerpFactory } from "src/interfaces/IPerpFactory.sol";
import { IPerpGuardHook } from "src/interfaces/IPerpGuardHook.sol";
import { POOL_MANAGER, Q96, TICK_SPACING } from "src/libraries/Constants.sol";
import {
    Capacity,
    Cumulatives,
    FeeFund,
    ExitRateLimit,
    FundingState,
    OpenInterest,
    PricePair,
    SolvencyState,
    WithdrawalConfig
} from "src/libraries/Structs.sol";
import { PerpGuardHook } from "src/PerpGuardHook.sol";
import { WithdrawalController } from "src/WithdrawalController.sol";
import { IPerpMock } from "./../../mocks/IPerpMock.sol";
import { PerpFactoryTestBase } from "./../../utils/PerpFactoryTestBase.sol";

contract PerpFactoryIntegrationTest is PerpFactoryTestBase {
    using SafeCastLib for *;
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
            )
            .toId();
        vm.expectEmit(expectedPerp);
        emit IPerp.SetGovernor(address(governor));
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
        IPerpMock newPerp = IPerpMock(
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
        assertEq(address(perpController), _predictController(users.perpOwner));
        assertEq(perpController.perp(), address(newPerp));
        WithdrawalConfig memory config = openWithdrawalConfig();
        ExitRateLimit memory expectedRateLimit = ExitRateLimit({
            capacity: config.capacity,
            available: config.capacity,
            refillPerSecond: config.refillPerSecond,
            lastUpdated: block.timestamp.toUint48()
        });
        assertRateLimit(perpController, expectedRateLimit);
        assertEq(perpController.challengeWindow(), config.challengeWindow);
        assertEq(perpController.nextClaimId(), 1);
        assertEq(perpController.totalReserved(), 0);
        assertEq(newPerp.emaWindow(), EMA_WINDOW);
        assertEq(newPerp.latency(), LATENCY);

        // module params initialized
        assertEq(newPerp.modules(), modules);

        // misc perp state
        assertEq(address(newPerp.protocolFeeManager()), address(protocolFeeManager));
        assertEq(newPerp.protocolFee(), PROTOCOL_FEE);
        assertEq(newPerp.nextPosId(), 1);

        // last touch timestamp
        assertEq(newPerp.rates().lastTouch, block.timestamp);

        // currency balances
        address currency0 = Currency.unwrap(newPerp.currency0());
        address currency1 = Currency.unwrap(newPerp.currency1());
        uint256 supply = type(uint120).max;
        assertEq(currency0, expectedCurrency0);
        assertEq(currency1, expectedCurrency1);
        assertTrue(AccountingToken(currency0).isInitialized());
        assertTrue(AccountingToken(currency1).isInitialized());
        assertEq(currency0.totalSupply(), supply);
        assertEq(currency1.totalSupply(), supply);
        assertEq(POOL_MANAGER.balanceOf(address(newPerp), uint160(currency0)), supply);
        assertEq(POOL_MANAGER.balanceOf(address(newPerp), uint160(currency1)), supply);
        assertEq(currency0.balanceOf(address(POOL_MANAGER)), supply);
        assertEq(currency1.balanceOf(address(POOL_MANAGER)), supply);

        // uniswap pool state
        PoolKey memory poolKey = newPerp.poolKey();
        assertEq(PoolId.unwrap(newPerp.poolId()), PoolId.unwrap(poolKey.toId()));
        assertEq(address(poolKey.hooks), TEST_PERP_GUARD_HOOK);
        assertEq(address(newPerp.hooks()), TEST_PERP_GUARD_HOOK);
        assertEq(PerpGuardHook(TEST_PERP_GUARD_HOOK).PERP_FACTORY(), address(perpFactory));
        assertEq(PerpGuardHook(TEST_PERP_GUARD_HOOK).perps(newPerp.poolId()), address(newPerp));
        (uint160 sqrtAmmPriceX96,, uint24 nativeProtocolFee, uint24 nativeLpFee) =
            StateLibrary.getSlot0(POOL_MANAGER, poolKey.toId());
        uint256 squaredIndex = INITIAL_INDEX * Q96;
        assertLe(uint256(sqrtAmmPriceX96) * sqrtAmmPriceX96, squaredIndex);
        assertGt((uint256(sqrtAmmPriceX96) + 1) ** 2, squaredIndex);
        assertEq(nativeProtocolFee, 0, "both native protocol fee directions start disabled");
        assertEq(nativeLpFee, 0);
        assertEq(poolKey.fee, 0);
        assertEq(poolKey.tickSpacing, TICK_SPACING);
        assertEq(newPerp.rates().lastMark, INITIAL_INDEX);
        assertEq(newPerp.accountedTvl(), 0);
        assertEq(newPerp.solvencyState(), SolvencyState(0, 0));
        assertEq(newPerp.capacity(), Capacity(0, 0));
        assertEq(newPerp.openInterest(), OpenInterest(0, 0));
        assertEq(newPerp.feeFund(), FeeFund(0, 0, 0));
        assertEq(newPerp.fundingState(), FundingState(0, 0, 0));
        assertEq(newPerp.cumulatives(), Cumulatives(0, 0, 0, 0, 0, 0, 0, 0));
        (uint128 longClose, uint128 shortClose) = newPerp.physicalCloseCapacity();
        assertEq(longClose, 0);
        assertEq(shortClose, 0);
        approveUsers(newPerp);
        uint256 posId = openMaker(newPerp, maker1Params());
        assertEq(newPerp.positionOwner(posId), users.maker1);
        PricePair memory initialEmas = newPerp.emas();
        PricePair memory expectedEmas =
            PricePair({ ammPrice: INITIAL_INDEX.toUint128(), index: INITIAL_INDEX.toUint128() });
        assertEq(initialEmas, expectedEmas);
    }

    function test_setPerpImplementation_AppliesToNewPerpsOnly() public {
        address previous = perpFactory.perpImplementation();
        address next = deployCode("PerpV2.sol");

        vm.expectEmit(address(perpFactory));
        emit IPerpFactory.PerpImplementationSet(previous, next);
        vm.prank(users.owner);
        perpFactory.setPerpImplementation(next);
        assertEq(perpFactory.perpImplementation(), next);

        IPerp created = createPerp(modules);
        assertEq(implementationOf(address(perp)), previous, "deployed market keeps its implementation");
        assertEq(implementationOf(address(created)), next, "new market uses the new implementation");
        assertEq(created.owner(), users.perpOwner);
        assertEq(PerpGuardHook(TEST_PERP_GUARD_HOOK).perps(created.poolId()), address(created));
    }

    /// @dev Salts are namespaced by caller, so an attacker reusing a creator's salt cannot squat its addresses.
    function test_createPerp_SameSaltHasIndependentCallerNamespaces() public {
        IPerp squatted = _createWithSalt(users.attacker);
        IPerp created = _createWithSalt(users.perpOwner);
        assertNotEq(address(created), address(squatted));
        assertNotEq(Currency.unwrap(created.currency0()), Currency.unwrap(squatted.currency0()));
        assertNotEq(Currency.unwrap(created.currency1()), Currency.unwrap(squatted.currency1()));
        assertNotEq(created.withdrawalController(), squatted.withdrawalController());
    }

    function test_createPerp_Reverts_AtLateRegistration() public {
        (address currency0, address currency1) = _predictCurrencies(users.perpOwner);
        PoolKey memory key =
            PoolKey(Currency.wrap(currency0), Currency.wrap(currency1), 0, TICK_SPACING, IHooks(TEST_PERP_GUARD_HOOK));
        vm.prank(address(perpFactory));
        PerpGuardHook(TEST_PERP_GUARD_HOOK).registerPerp(key, users.attacker);
        // Read the nonce after the pranked call, which Foundry 1.8 charges to the factory.
        address expectedPerp = vm.computeCreateAddress(address(perpFactory), vm.getNonce(address(perpFactory)) + 3);
        vm.expectCall(TEST_PERP_GUARD_HOOK, abi.encodeCall(IPerpGuardHook.registerPerp, (key, expectedPerp)));
        vm.expectRevert(IPerpGuardHook.UnauthorizedPoolAction.selector);
        vm.prank(users.perpOwner);
        perpFactory.createPerp(
            users.perpOwner, address(governor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
        );
    }

    function _predictController(address caller) internal view returns (address) {
        bytes32 baseSalt = keccak256(abi.encode(caller, PERP_SALT));
        return LibClone.predictDeterministicAddress(
            address(withdrawalControllerImpl), keccak256(abi.encode(baseSalt, 2)), address(perpFactory)
        );
    }
}
