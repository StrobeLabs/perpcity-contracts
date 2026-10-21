// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../Base.sol";
import {Perp} from "src/Perp.sol";
import {PerpFactory} from "src/PerpFactory.sol";
import {WithdrawalController} from "src/WithdrawalController.sol";
import {Errors} from "src/libraries/Errors.sol";
import {ConfigurableBeacon, NoIndexBeacon} from "../../mocks/Beacon.sol";
import {PerpGuardHook} from "src/PerpGuardHook.sol";
import {Modules} from "src/libraries/Structs.sol";
import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";
import {IFees} from "src/interfaces/modules/IFees.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {FixedPointMathLib} from "solady/src/utils/FixedPointMathLib.sol";
import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import {IPerpFactory} from "src/interfaces/IPerpFactory.sol";
import {IdentityBeacon} from "@strobe/beacons/src/core/identity/IdentityBeacon.sol";
import {LibClone} from "solady/src/utils/LibClone.sol";
import {POOL_MANAGER, Q96, TICK_SPACING} from "src/libraries/Constants.sol";
import {AccountingToken} from "src/AccountingToken.sol";
import {WithdrawalConfig} from "src/libraries/Structs.sol";
import {PerpV2, WrongUUIDImplementation} from "../../mocks/PerpV2.sol";

contract CreatePerpTest is Base {
    using SafeTransferLib for address;

    // Reverts

    function test_createPerp_Reverts_EmaWindowTooLow() public {
        uint24 emaWindow = 0;
        vm.expectRevert(Errors.EmaWindowTooLow.selector);
        perpFactory.createPerp(
            users.perpOwner, address(marketGovernor), modules, emaWindow, LATENCY, PERP_SALT, openWithdrawalConfig()
        );
    }

    function test_createPerp_Reverts_UnavailableMaxSwapFee() public {
        bytes memory failure = abi.encodeWithSignature("ModuleUnavailable()");
        vm.mockCallRevert(address(modules.fees), abi.encodeCall(IFees.maxSwapFee, ()), failure);
        vm.expectRevert(failure);
        perpFactory.createPerp(
            users.perpOwner, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
        );
    }

    function test_createPerp_Reverts_StartingPriceTooLow() public {
        uint256 indexX96 = Q96 / 1000001; // slightly less than minimum of 1e-6
        IBeacon beacon = new IdentityBeacon(ecdsaVerifier, indexX96);
        modules.beacon = beacon;

        vm.expectRevert(Errors.PriceOutsideRange.selector);
        perpFactory.createPerp(
            users.perpOwner, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
        );
    }

    function test_createPerp_Reverts_StartingPriceTooHigh() public {
        uint256 indexX96 = Q96 * 1000001; // slightly greater than maximum of 1e6
        IBeacon beacon = new IdentityBeacon(ecdsaVerifier, indexX96);
        modules.beacon = beacon;

        vm.expectRevert(Errors.PriceOutsideRange.selector);
        perpFactory.createPerp(
            users.perpOwner, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
        );
    }

    function test_createPerp_Reverts_BeaconMissingIndexAbi() public {
        modules.beacon = IBeacon(address(new NoIndexBeacon()));
        vm.expectRevert(Errors.BeaconIndexUnreadable.selector);
        perpFactory.createPerp(
            users.perpOwner, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
        );
    }

    function test_createPerp_Reverts_StaleBeacon() public {
        vm.warp(LATENCY + 1 days);
        modules.beacon = new ConfigurableBeacon(INITIAL_INDEX, block.timestamp - LATENCY - 1);
        vm.expectRevert(Errors.StaleBeaconIndex.selector);
        perpFactory.createPerp(
            users.perpOwner, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
        );
    }

    function test_createPerp_Reverts_FutureBeaconTimestamp() public {
        modules.beacon = new ConfigurableBeacon(INITIAL_INDEX, block.timestamp + 1);
        vm.expectRevert(Errors.StaleBeaconIndex.selector);
        perpFactory.createPerp(
            users.perpOwner, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
        );
    }

    function test_unlockCallback_Reverts_NotPoolManager() public {
        vm.expectRevert(IPerpFactory.NotPoolManager.selector);
        perpFactory.unlockCallback("");
    }

    function test_constructor_Reverts_NotAContract() public {
        address eoa = makeAddr("EOA");
        address controllerImpl = address(new WithdrawalController());
        address perpImpl = perpFactory.perpImplementation();

        vm.expectRevert(IPerpFactory.NotAContract.selector);
        new PerpFactory(address(accountingTokenImpl), protocolFeeManager, TEST_PERP_GUARD_HOOK, eoa, perpImpl);

        vm.expectRevert(IPerpFactory.NotAContract.selector);
        new PerpFactory(eoa, protocolFeeManager, TEST_PERP_GUARD_HOOK, controllerImpl, perpImpl);

        vm.expectRevert(IPerpFactory.NotAContract.selector);
        new PerpFactory(address(accountingTokenImpl), protocolFeeManager, TEST_PERP_GUARD_HOOK, controllerImpl, eoa);
    }

    function test_constructor_Reverts_InvalidPerpImplementation() public {
        address controllerImpl = address(new WithdrawalController());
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
        protocolFeeManager.transferOwnership(users.maker1);
        vm.prank(users.owner);
        vm.expectRevert(IPerpFactory.NotProtocolOwner.selector);
        perpFactory.setPerpImplementation(next);

        vm.prank(users.maker1);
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

    function test_createPerp_Reverts_ZeroGovernor() public {
        vm.expectRevert(Errors.ZeroAddress.selector);
        perpFactory.createPerp(
            users.perpOwner, address(0), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
        );
    }

    function test_createPerp_Reverts_DuplicateCallerAndSalt() public {
        _createWithSalt(users.maker1, users.perpOwner);
        vm.expectRevert(LibClone.DeploymentFailed.selector);
        vm.prank(users.maker1);
        perpFactory.createPerp(
            users.attacker, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
        );
    }

    // Happy paths

    function test_createPerp() public {
        // Two token clones and one controller clone are created before the market proxy.
        address expectedMarket = vm.computeCreateAddress(address(perpFactory), vm.getNonce(address(perpFactory)) + 3);
        uint160 expectedSqrtPrice = uint160(FixedPointMathLib.mulSqrt(INITIAL_INDEX, Q96));
        vm.expectEmit(address(perpFactory));
        emit IPerpFactory.PerpCreated(
            expectedMarket,
            _expectedPoolId(),
            modules,
            INITIAL_INDEX,
            EMA_WINDOW,
            LATENCY,
            PROTOCOL_FEE,
            expectedSqrtPrice,
            TickMath.getTickAtSqrtPrice(expectedSqrtPrice),
            users.perpOwner
        );

        Perp market = Perp(
            perpFactory.createPerp(
                users.perpOwner,
                address(marketGovernor),
                modules,
                EMA_WINDOW,
                LATENCY,
                PERP_SALT,
                openWithdrawalConfig()
            )
        );

        assertEq(address(market), expectedMarket);

        // an ERC-1967 proxy of the factory's current implementation
        assertEq(implementationOf(address(market)), perpFactory.perpImplementation());

        // params initialized
        assertEq(market.owner(), users.perpOwner);
        assertEq(market.governor(), address(marketGovernor));
        WithdrawalController controller = WithdrawalController(market.withdrawalController());
        assertEq(controller.perp(), address(market));
        WithdrawalConfig memory config = openWithdrawalConfig();
        (uint128 capacity, uint128 available, uint128 refill, uint48 lastUpdated) = controller.rateLimit();
        assertEq(capacity, config.capacity);
        assertEq(available, config.capacity);
        assertEq(refill, config.refillPerSecond);
        assertEq(lastUpdated, block.timestamp);
        assertEq(controller.challengeWindow(), config.challengeWindow);
        assertEq(controller.nextClaimId(), 1);
        assertEq(controller.totalReserved(), 0);
        assertEq(market.emaWindow(), EMA_WINDOW);
        assertEq(market.latency(), LATENCY);

        // module params initialized
        Modules memory stored = market.modules();
        assertEq(address(stored.beacon), address(modules.beacon));
        assertEq(address(stored.fees), address(modules.fees));
        assertEq(address(stored.funding), address(modules.funding));
        assertEq(address(stored.marginRatios), address(modules.marginRatios));
        assertEq(address(stored.priceImpact), address(modules.priceImpact));
        assertEq(address(stored.pricing), address(modules.pricing));

        // misc perp state
        assertEq(address(market.protocolFeeManager()), address(protocolFeeManager));
        assertEq(market.protocolFee(), PROTOCOL_FEE);
        assertEq(market.nextPosId(), 1);

        // last touch timestamp
        assertEq(market.rates().lastTouch, block.timestamp);

        // currency balances
        address currency0 = Currency.unwrap(market.currency0());
        address currency1 = Currency.unwrap(market.currency1());
        uint256 supply = AccountingToken(currency0).ACCOUNTING_TOKEN_SUPPLY();
        assertEq(currency0.totalSupply(), supply);
        assertEq(currency1.totalSupply(), supply);
        assertEq(POOL_MANAGER.balanceOf(address(market), uint160(currency0)), supply);
        assertEq(POOL_MANAGER.balanceOf(address(market), uint160(currency1)), supply);
        assertEq(currency0.balanceOf(address(POOL_MANAGER)), supply);
        assertEq(currency1.balanceOf(address(POOL_MANAGER)), currency1.totalSupply());

        // uniswap pool state
        PoolKey memory poolKey = market.poolKey();
        assertEq(PoolId.unwrap(market.poolId()), PoolId.unwrap(poolKey.toId()));
        assertEq(address(poolKey.hooks), TEST_PERP_GUARD_HOOK);
        assertEq(address(market.hooks()), TEST_PERP_GUARD_HOOK);
        assertEq(PerpGuardHook(TEST_PERP_GUARD_HOOK).PERP_FACTORY(), address(perpFactory));
        assertEq(PerpGuardHook(TEST_PERP_GUARD_HOOK).perps(market.poolId()), address(market));
        (uint160 sqrtAmmPriceX96,,,) = StateLibrary.getSlot0(POOL_MANAGER, poolKey.toId());
        uint256 ammPriceX96 = FixedPointMathLib.fullMulDiv(sqrtAmmPriceX96, sqrtAmmPriceX96, Q96);
        assertApproxEqRel(ammPriceX96, INITIAL_INDEX, 0.0001e18); // 0.01% delta

        approveUsers(market);
        uint256 posId = openMaker(market, maker1Params());
        assertEq(market.positionOwner(posId), users.maker1);
    }

    function test_setPerpImplementation() public {
        address previous = perpFactory.perpImplementation();
        address next = address(new PerpV2());

        vm.expectEmit(address(perpFactory));
        emit IPerpFactory.PerpImplementationSet(previous, next);
        vm.prank(users.owner);
        perpFactory.setPerpImplementation(next);
        assertEq(perpFactory.perpImplementation(), next);

        Perp created = Perp(
            perpFactory.createPerp(
                users.maker1,
                address(marketGovernor),
                modules,
                EMA_WINDOW,
                LATENCY,
                bytes32("second"),
                openWithdrawalConfig()
            )
        );
        assertEq(implementationOf(address(perp)), previous, "deployed market keeps its implementation");
        assertEq(implementationOf(address(created)), next, "new market uses the new implementation");
        assertEq(created.owner(), users.maker1);
        assertEq(PerpGuardHook(TEST_PERP_GUARD_HOOK).perps(created.poolId()), address(created));
    }

    function test_createPerp_SameSaltHasIndependentCallerNamespaces() public {
        Perp first = _createWithSalt(users.maker1, users.perpOwner);
        Perp second = _createWithSalt(users.maker2, users.maker2);
        assertNotEq(address(first), address(second));
        assertNotEq(Currency.unwrap(first.currency0()), Currency.unwrap(second.currency0()));
        assertNotEq(Currency.unwrap(first.currency1()), Currency.unwrap(second.currency1()));
        assertNotEq(first.withdrawalController(), second.withdrawalController());
    }

    // Helpers

    function _expectedPoolId() internal view returns (PoolId) {
        bytes32 baseSalt = keccak256(abi.encode(address(this), PERP_SALT));
        address first = LibClone.predictDeterministicAddress(
            address(accountingTokenImpl), keccak256(abi.encode(baseSalt, 0)), address(perpFactory)
        );
        address second = LibClone.predictDeterministicAddress(
            address(accountingTokenImpl), keccak256(abi.encode(baseSalt, 1)), address(perpFactory)
        );
        if (first > second) (first, second) = (second, first);
        return
            PoolKey(Currency.wrap(first), Currency.wrap(second), 0, TICK_SPACING, IHooks(TEST_PERP_GUARD_HOOK)).toId();
    }

    function _createWithSalt(address caller, address owner) internal returns (Perp market) {
        vm.prank(caller);
        market = Perp(
            perpFactory.createPerp(
                owner, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
            )
        );
        bytes32 baseSalt = keccak256(abi.encode(caller, PERP_SALT));
        address currency0 = LibClone.predictDeterministicAddress(
            address(accountingTokenImpl), keccak256(abi.encode(baseSalt, 0)), address(perpFactory)
        );
        address currency1 = LibClone.predictDeterministicAddress(
            address(accountingTokenImpl), keccak256(abi.encode(baseSalt, 1)), address(perpFactory)
        );
        if (currency0 > currency1) (currency0, currency1) = (currency1, currency0);
        assertEq(Currency.unwrap(market.currency0()), currency0);
        assertEq(Currency.unwrap(market.currency1()), currency1);
        assertEq(market.owner(), owner);
        assertEq(market.governor(), address(marketGovernor));
        assertEq(WithdrawalController(market.withdrawalController()).perp(), address(market));
        assertEq(PerpGuardHook(TEST_PERP_GUARD_HOOK).perps(market.poolId()), address(market));
    }
}
