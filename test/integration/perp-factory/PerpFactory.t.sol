// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IdentityBeacon} from "@strobe/beacons/src/core/identity/IdentityBeacon.sol";
import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {FixedPointMathLib} from "solady/src/utils/FixedPointMathLib.sol";
import {LibClone} from "solady/src/utils/LibClone.sol";
import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import {AccountingToken} from "src/AccountingToken.sol";
import {IPerpFactory} from "src/interfaces/IPerpFactory.sol";
import {IFees} from "src/interfaces/modules/IFees.sol";
import {POOL_MANAGER, Q96, TICK_SPACING} from "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import {WithdrawalConfig} from "src/libraries/Structs.sol";
import {Perp} from "src/Perp.sol";
import {PerpFactory} from "src/PerpFactory.sol";
import {PerpGuardHook} from "src/PerpGuardHook.sol";
import {WithdrawalController} from "src/WithdrawalController.sol";

import {Base} from "../../Base.sol";
import {ConfigurableBeacon, NoIndexBeacon} from "../../mocks/Beacon.sol";
import {PerpV2, WrongUUIDImplementation} from "../../mocks/PerpV2.sol";

contract PerpFactoryTest is Base {
    using SafeTransferLib for address;

    // starting indexes just outside the [1e-6, 1e6] range a market can start at
    uint256 internal constant INDEX_BELOW_MIN = Q96 / 1_000_001;
    uint256 internal constant INDEX_ABOVE_MAX = Q96 * 1_000_001;

    // Reverts

    function test_createPerp_Reverts_EmaWindowTooLow() public {
        uint24 emaWindow = 0;
        vm.expectRevert(Errors.EmaWindowTooLow.selector);
        vm.prank(users.perpOwner);
        perpFactory.createPerp(
            users.perpOwner, address(governor), modules, emaWindow, LATENCY, PERP_SALT, openWithdrawalConfig()
        );
    }

    function test_createPerp_Reverts_UnavailableMaxSwapFee() public {
        bytes memory failure = abi.encodeWithSignature("ModuleUnavailable()");
        vm.mockCallRevert(address(modules.fees), abi.encodeCall(IFees.maxSwapFee, ()), failure);
        vm.expectRevert(failure);
        vm.prank(users.perpOwner);
        perpFactory.createPerp(
            users.perpOwner, address(governor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
        );
    }

    function test_createPerp_Reverts_StartingPriceTooLow() public {
        modules.beacon = new IdentityBeacon(ecdsaVerifier, INDEX_BELOW_MIN);

        vm.expectRevert(Errors.PriceOutsideRange.selector);
        vm.prank(users.perpOwner);
        perpFactory.createPerp(
            users.perpOwner, address(governor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
        );
    }

    function test_createPerp_Reverts_StartingPriceTooHigh() public {
        modules.beacon = new IdentityBeacon(ecdsaVerifier, INDEX_ABOVE_MAX);

        vm.expectRevert(Errors.PriceOutsideRange.selector);
        vm.prank(users.perpOwner);
        perpFactory.createPerp(
            users.perpOwner, address(governor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
        );
    }

    function test_createPerp_Reverts_BeaconMissingIndexAbi() public {
        modules.beacon = IBeacon(address(new NoIndexBeacon()));
        vm.expectRevert(Errors.BeaconIndexUnreadable.selector);
        vm.prank(users.perpOwner);
        perpFactory.createPerp(
            users.perpOwner, address(governor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
        );
    }

    function test_createPerp_Reverts_StaleBeacon() public {
        vm.warp(LATENCY + 1 days);
        modules.beacon = new ConfigurableBeacon(INITIAL_INDEX, block.timestamp - LATENCY - 1);
        vm.expectRevert(Errors.StaleBeaconIndex.selector);
        vm.prank(users.perpOwner);
        perpFactory.createPerp(
            users.perpOwner, address(governor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
        );
    }

    function test_createPerp_Reverts_FutureBeaconTimestamp() public {
        modules.beacon = new ConfigurableBeacon(INITIAL_INDEX, block.timestamp + 1);
        vm.expectRevert(Errors.StaleBeaconIndex.selector);
        vm.prank(users.perpOwner);
        perpFactory.createPerp(
            users.perpOwner, address(governor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
        );
    }

    function test_createPerp_Reverts_ZeroGovernor() public {
        vm.expectRevert(Errors.ZeroAddress.selector);
        vm.prank(users.perpOwner);
        perpFactory.createPerp(
            users.perpOwner, address(0), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
        );
    }

    /// @dev The salt namespace is the caller's, so reusing it fails even for a different market owner.
    function test_createPerp_Reverts_DuplicateCallerAndSalt() public {
        _createWithSalt(users.perpOwner);
        vm.expectRevert(LibClone.DeploymentFailed.selector);
        vm.prank(users.perpOwner);
        perpFactory.createPerp(
            users.attacker, address(governor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
        );
    }

    function test_unlockCallback_Reverts_NotPoolManager() public {
        vm.expectRevert(IPerpFactory.NotPoolManager.selector);
        vm.prank(users.attacker);
        perpFactory.unlockCallback("");
    }

    function test_constructor_Reverts_NotAContract() public {
        address eoa = users.owner;
        address controllerImpl = address(withdrawalControllerImpl);
        address perpImpl = perpFactory.perpImplementation();

        vm.expectRevert(IPerpFactory.NotAContract.selector);
        new PerpFactory(address(accountingTokenImpl), protocolFeeManager, TEST_PERP_GUARD_HOOK, eoa, perpImpl);

        vm.expectRevert(IPerpFactory.NotAContract.selector);
        new PerpFactory(eoa, protocolFeeManager, TEST_PERP_GUARD_HOOK, controllerImpl, perpImpl);

        vm.expectRevert(IPerpFactory.NotAContract.selector);
        new PerpFactory(address(accountingTokenImpl), protocolFeeManager, TEST_PERP_GUARD_HOOK, controllerImpl, eoa);
    }

    function test_constructor_Reverts_InvalidPerpImplementation() public {
        address controllerImpl = address(withdrawalControllerImpl);
        vm.expectRevert(IPerpFactory.InvalidPerpImplementation.selector);
        new PerpFactory(
            address(accountingTokenImpl), protocolFeeManager, TEST_PERP_GUARD_HOOK, controllerImpl, controllerImpl
        );
    }

    function test_setPerpImplementation_Reverts_NotProtocolOwner() public {
        address next = address(new PerpV2());

        vm.prank(users.perpOwner);
        vm.expectRevert(IPerpFactory.NotProtocolOwner.selector);
        perpFactory.setPerpImplementation(next);

        // The authority follows ProtocolFeeManager ownership.
        vm.prank(users.owner);
        protocolFeeManager.transferOwnership(users.perpOwner);
        vm.prank(users.owner);
        vm.expectRevert(IPerpFactory.NotProtocolOwner.selector);
        perpFactory.setPerpImplementation(next);

        vm.prank(users.perpOwner);
        perpFactory.setPerpImplementation(next);
    }

    function test_setPerpImplementation_Reverts_InvalidImplementation() public {
        address wrongUUID = address(new WrongUUIDImplementation());

        vm.startPrank(users.owner);
        vm.expectRevert(IPerpFactory.NotAContract.selector);
        perpFactory.setPerpImplementation(address(0));
        vm.expectRevert(IPerpFactory.NotAContract.selector);
        perpFactory.setPerpImplementation(users.perpOwner);
        vm.expectRevert(IPerpFactory.InvalidPerpImplementation.selector);
        perpFactory.setPerpImplementation(address(accountingTokenImpl));
        vm.expectRevert(IPerpFactory.InvalidPerpImplementation.selector);
        perpFactory.setPerpImplementation(wrongUUID);
        vm.expectRevert(IPerpFactory.InvalidPerpImplementation.selector);
        perpFactory.setPerpImplementation(address(perp));
        vm.stopPrank();
    }

    // Happy paths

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

    // Helpers

    /// @dev Creates a market owned by `creator` with `PERP_SALT` and checks its predicted addresses and wiring.
    function _createWithSalt(address creator) internal returns (Perp newPerp) {
        vm.prank(creator);
        newPerp = Perp(
            perpFactory.createPerp(
                creator, address(governor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
            )
        );
        (address currency0, address currency1) = _predictCurrencies(creator);
        assertEq(Currency.unwrap(newPerp.currency0()), currency0);
        assertEq(Currency.unwrap(newPerp.currency1()), currency1);
        assertEq(newPerp.owner(), creator);
        assertEq(newPerp.governor(), address(governor));
        assertEq(WithdrawalController(newPerp.withdrawalController()).perp(), address(newPerp));
        assertEq(PerpGuardHook(TEST_PERP_GUARD_HOOK).perps(newPerp.poolId()), address(newPerp));
    }

    /// @dev The sorted accounting-token clones the factory creates when `caller` uses `PERP_SALT`.
    function _predictCurrencies(address caller) internal view returns (address currency0, address currency1) {
        bytes32 baseSalt = keccak256(abi.encode(caller, PERP_SALT));
        currency0 = LibClone.predictDeterministicAddress(
            address(accountingTokenImpl), keccak256(abi.encode(baseSalt, 0)), address(perpFactory)
        );
        currency1 = LibClone.predictDeterministicAddress(
            address(accountingTokenImpl), keccak256(abi.encode(baseSalt, 1)), address(perpFactory)
        );
        if (currency0 > currency1) (currency0, currency1) = (currency1, currency0);
    }
}
