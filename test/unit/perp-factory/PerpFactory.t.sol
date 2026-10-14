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
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {FixedPointMathLib} from "solady/src/utils/FixedPointMathLib.sol";
import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import {IPerpFactory} from "src/interfaces/IPerpFactory.sol";
import {IdentityBeacon} from "@strobe/beacons/src/core/identity/IdentityBeacon.sol";
import {LibClone} from "solady/src/utils/LibClone.sol";
import {POOL_MANAGER, Q96, MAX_SQRT_PRICE_X96, TICK_SPACING} from "src/libraries/Constants.sol";
import {console2} from "forge-std/console2.sol";
import {PerpV2, WrongUUIDImplementation} from "../../mocks/PerpV2.sol";

contract CreatePerpTest is Base {
    using SafeTransferLib for address;

    function test_createPerp() public {
        uint256 gasBefore = gasleft();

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

        uint256 gasAfter = gasleft();
        console2.log("createPerp gas used", gasBefore - gasAfter);

        // an ERC-1967 proxy of the factory's current implementation
        assertEq(implementationOf(address(market)), perpFactory.perpImplementation());

        // params initialized
        assertEq(market.owner(), users.perpOwner);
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
        assertEq(currency0.balanceOf(address(POOL_MANAGER)), currency0.totalSupply());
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

    function test_createPerp_Reverts_EmaWindowTooLow() public {
        uint24 emaWindow = 0;
        vm.expectRevert(Errors.EmaWindowTooLow.selector);
        perpFactory.createPerp(
            users.perpOwner, address(marketGovernor), modules, emaWindow, LATENCY, PERP_SALT, openWithdrawalConfig()
        );
    }

    function test_createPerp_Reverts_UnavailableMaxSwapFee() public {
        vm.mockCallRevert(address(modules.fees), abi.encodeCall(IFees.maxSwapFee, ()), "");
        vm.expectRevert();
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

    function test_createPerp_DirectPoolInitializeRevertsAndDoesNotBlockFactory() public {
        bytes32 baseSalt = keccak256(abi.encode(address(this), PERP_SALT));
        address currency0 = LibClone.predictDeterministicAddress(
            address(accountingTokenImpl), keccak256(abi.encode(baseSalt, 0)), address(perpFactory)
        );
        address currency1 = LibClone.predictDeterministicAddress(
            address(accountingTokenImpl), keccak256(abi.encode(baseSalt, 1)), address(perpFactory)
        );
        if (currency0 > currency1) (currency0, currency1) = (currency1, currency0);

        PoolKey memory predictedPoolKey = PoolKey({
            currency0: Currency.wrap(currency0),
            currency1: Currency.wrap(currency1),
            fee: 0,
            tickSpacing: TICK_SPACING,
            hooks: IHooks(TEST_PERP_GUARD_HOOK)
        });

        vm.prank(users.attacker);
        vm.expectRevert();
        POOL_MANAGER.initialize(predictedPoolKey, uint160(Q96));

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

        assertEq(PoolId.unwrap(market.poolId()), PoolId.unwrap(predictedPoolKey.toId()));
    }

    function test_unlockCallback_Reverts_NotPoolManager() public {
        vm.expectRevert(IPerpFactory.NotPoolManager.selector);
        perpFactory.unlockCallback("");
    }

    function test_createPerp_DirectPoolManagerActionsRevert() public {
        DirectPoolActor actor = new DirectPoolActor();
        PoolKey memory key = perp.poolKey();

        vm.expectRevert();
        actor.swap(key, SwapParams({zeroForOne: false, amountSpecified: -1, sqrtPriceLimitX96: MAX_SQRT_PRICE_X96}));

        vm.expectRevert();
        actor.modifyLiquidity(
            key,
            ModifyLiquidityParams({
                tickLower: MAKER_1_TICK_LOWER,
                tickUpper: MAKER_1_TICK_UPPER,
                liquidityDelta: int256(uint256(MAKER_1_LIQUIDITY)),
                salt: bytes32(0)
            })
        );

        vm.expectRevert();
        actor.modifyLiquidity(
            key,
            ModifyLiquidityParams({
                tickLower: MAKER_1_TICK_LOWER, tickUpper: MAKER_1_TICK_UPPER, liquidityDelta: -1, salt: bytes32(0)
            })
        );

        vm.expectRevert();
        actor.donate(key, 0, 1);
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
        assertEq(perpFactory.perpImplementation(), next);
    }

    function test_setPerpImplementation_Reverts_InvalidImplementation() public {
        address previous = perpFactory.perpImplementation();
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

        assertEq(perpFactory.perpImplementation(), previous);
    }

    function test_createPerp_Reverts_ZeroGovernor() public {
        vm.expectRevert(Errors.ZeroAddress.selector);
        perpFactory.createPerp(
            users.perpOwner, address(0), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
        );
    }
}

contract DirectPoolActor is IUnlockCallback {
    uint8 internal constant ACTION_MODIFY_LIQUIDITY = 0;
    uint8 internal constant ACTION_SWAP = 1;
    uint8 internal constant ACTION_DONATE = 2;

    function modifyLiquidity(PoolKey memory key, ModifyLiquidityParams memory params) external {
        POOL_MANAGER.unlock(abi.encode(ACTION_MODIFY_LIQUIDITY, abi.encode(key, params)));
    }

    function swap(PoolKey memory key, SwapParams memory params) external {
        POOL_MANAGER.unlock(abi.encode(ACTION_SWAP, abi.encode(key, params)));
    }

    function donate(PoolKey memory key, uint256 amount0, uint256 amount1) external {
        POOL_MANAGER.unlock(abi.encode(ACTION_DONATE, abi.encode(key, amount0, amount1)));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == address(POOL_MANAGER));

        (uint8 action, bytes memory params) = abi.decode(data, (uint8, bytes));
        if (action == ACTION_MODIFY_LIQUIDITY) {
            (PoolKey memory key, ModifyLiquidityParams memory modifyParams) =
                abi.decode(params, (PoolKey, ModifyLiquidityParams));
            POOL_MANAGER.modifyLiquidity(key, modifyParams, "");
        } else if (action == ACTION_SWAP) {
            (PoolKey memory key, SwapParams memory swapParams) = abi.decode(params, (PoolKey, SwapParams));
            POOL_MANAGER.swap(key, swapParams, "");
        } else if (action == ACTION_DONATE) {
            (PoolKey memory key, uint256 amount0, uint256 amount1) = abi.decode(params, (PoolKey, uint256, uint256));
            POOL_MANAGER.donate(key, amount0, amount1, "");
        }

        return "";
    }
}
