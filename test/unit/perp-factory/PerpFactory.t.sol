// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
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
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {IPerpFactory} from "src/interfaces/IPerpFactory.sol";
import {IdentityBeacon} from "@strobe/beacons/src/core/identity/IdentityBeacon.sol";
import {LibClone} from "@solady/src/utils/LibClone.sol";
import {POOL_MANAGER, Q96, MAX_SQRT_PRICE_X96, TICK_SPACING, USDC} from "src/libraries/Constants.sol";
import {console2} from "forge-std/console2.sol";
import {PerpV2, WrongUUIDImplementation} from "../../mocks/PerpV2.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";

contract CreatePerpTest is Base {
    using SafeTransferLib for address;

    function test_createPerp() public {
        uint256 gasBefore = gasleft();

        Perp perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
            )
        );

        uint256 gasAfter = gasleft();
        console2.log("createPerp gas used", gasBefore - gasAfter);

        // registered in perp factory
        assert(PERP_FACTORY.perps(address(perp)));

        // an ERC-1967 proxy of the factory's current implementation
        assertEq(_implementation(address(perp)), PERP_FACTORY.perpImplementation());

        // params initialized
        assertEq(perp.owner(), PERP_OWNER);
        assertEq(perp.emaWindow(), EMA_WINDOW);
        assertEq(perp.latency(), LATENCY);

        // module params initialized
        Modules memory stored = perp.modules();
        assertEq(address(stored.beacon), address(modules.beacon));
        assertEq(address(stored.fees), address(modules.fees));
        assertEq(address(stored.funding), address(modules.funding));
        assertEq(address(stored.marginRatios), address(modules.marginRatios));
        assertEq(address(stored.priceImpact), address(modules.priceImpact));
        assertEq(address(stored.pricing), address(modules.pricing));

        // misc perp state
        assertEq(address(perp.protocolFeeManager()), address(PROTOCOL_FEE_MANAGER));
        assertEq(perp.protocolFee(), PROTOCOL_FEE);
        assertEq(perp.nextPosId(), 1);

        // last touch timestamp
        assertEq(perp.rates().lastTouch, block.timestamp);

        // currency balances
        address currency0 = Currency.unwrap(perp.currency0());
        address currency1 = Currency.unwrap(perp.currency1());
        assertEq(currency0.balanceOf(address(POOL_MANAGER)), currency0.totalSupply());
        assertEq(currency1.balanceOf(address(POOL_MANAGER)), currency1.totalSupply());

        // uniswap pool state
        PoolKey memory poolKey = perp.poolKey();
        assertEq(PoolId.unwrap(perp.poolId()), PoolId.unwrap(poolKey.toId()));
        assertEq(address(poolKey.hooks), TEST_PERP_GUARD_HOOK);
        assertEq(address(perp.hooks()), TEST_PERP_GUARD_HOOK);
        assertEq(PerpGuardHook(TEST_PERP_GUARD_HOOK).PERP_FACTORY(), address(PERP_FACTORY));
        assertEq(PerpGuardHook(TEST_PERP_GUARD_HOOK).perps(perp.poolId()), address(perp));
        (uint160 sqrtAmmPriceX96,,,) = StateLibrary.getSlot0(POOL_MANAGER, poolKey.toId());
        uint256 ammPriceX96 = FixedPointMathLib.fullMulDiv(sqrtAmmPriceX96, sqrtAmmPriceX96, Q96);
        assertApproxEqRel(ammPriceX96, INITIAL_INDEX, 0.0001e18); // 0.01% delta

        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(perp), MAKER_1_MARGIN);
        uint256 posId = perp.openMaker(maker1Params);
        vm.stopPrank();
        assertEq(perp.positionOwner(posId), MAKER_1_HOLDER);
    }

    function test_createPerp_Reverts_EmaWindowTooLow() public {
        uint24 emaWindow = 0;
        vm.expectRevert(Errors.EmaWindowTooLow.selector);
        PERP_FACTORY.createPerp(
            PERP_OWNER, address(marketGovernor), modules, emaWindow, LATENCY, PERP_SALT, openWithdrawalConfig()
        );
    }

    function test_createPerp_Reverts_UnavailableMaxSwapFee() public {
        vm.mockCallRevert(address(modules.fees), abi.encodeCall(IFees.maxSwapFee, ()), "");
        vm.expectRevert();
        PERP_FACTORY.createPerp(
            PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
        );
    }

    function test_createPerp_Reverts_StartingPriceTooLow() public {
        uint256 indexX96 = Q96 / 1000001; // slightly less than minimum of 1e-6
        IBeacon beacon = new IdentityBeacon(ecdsaVerifier, indexX96);
        modules.beacon = beacon;

        vm.expectRevert(Errors.PriceOutsideRange.selector);
        PERP_FACTORY.createPerp(
            PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
        );
    }

    function test_createPerp_Reverts_StartingPriceTooHigh() public {
        uint256 indexX96 = Q96 * 1000001; // slightly greater than maximum of 1e6
        IBeacon beacon = new IdentityBeacon(ecdsaVerifier, indexX96);
        modules.beacon = beacon;

        vm.expectRevert(Errors.PriceOutsideRange.selector);
        PERP_FACTORY.createPerp(
            PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
        );
    }

    function test_createPerp_Reverts_BeaconMissingIndexAbi() public {
        modules.beacon = IBeacon(address(new NoIndexBeacon()));
        vm.expectRevert(Errors.BeaconIndexUnreadable.selector);
        PERP_FACTORY.createPerp(
            PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
        );
    }

    function test_createPerp_Reverts_StaleBeacon() public {
        vm.warp(LATENCY + 1 days);
        modules.beacon = new ConfigurableBeacon(INITIAL_INDEX, block.timestamp - LATENCY - 1);
        vm.expectRevert(Errors.StaleBeaconIndex.selector);
        PERP_FACTORY.createPerp(
            PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
        );
    }

    function test_createPerp_Reverts_FutureBeaconTimestamp() public {
        modules.beacon = new ConfigurableBeacon(INITIAL_INDEX, block.timestamp + 1);
        vm.expectRevert(Errors.StaleBeaconIndex.selector);
        PERP_FACTORY.createPerp(
            PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
        );
    }

    function test_createPerp_DirectPoolInitializeRevertsAndDoesNotBlockFactory() public {
        bytes32 baseSalt = keccak256(abi.encode(address(this), PERP_SALT));
        address currency0 = LibClone.predictDeterministicAddress(
            address(ACCOUNTING_TOKEN_IMPL), keccak256(abi.encode(baseSalt, 0)), address(PERP_FACTORY)
        );
        address currency1 = LibClone.predictDeterministicAddress(
            address(ACCOUNTING_TOKEN_IMPL), keccak256(abi.encode(baseSalt, 1)), address(PERP_FACTORY)
        );
        if (currency0 > currency1) (currency0, currency1) = (currency1, currency0);

        PoolKey memory predictedPoolKey = PoolKey({
            currency0: Currency.wrap(currency0),
            currency1: Currency.wrap(currency1),
            fee: 0,
            tickSpacing: TICK_SPACING,
            hooks: IHooks(TEST_PERP_GUARD_HOOK)
        });

        vm.prank(makeAddr("attacker"));
        vm.expectRevert();
        POOL_MANAGER.initialize(predictedPoolKey, uint160(Q96));

        Perp perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
            )
        );

        assert(PERP_FACTORY.perps(address(perp)));
        assertEq(PoolId.unwrap(perp.poolId()), PoolId.unwrap(predictedPoolKey.toId()));
    }

    function test_unlockCallback_Reverts_NotPoolManager() public {
        vm.expectRevert(IPerpFactory.NotPoolManager.selector);
        PERP_FACTORY.unlockCallback("");
    }

    function test_createPerp_DirectPoolManagerActionsRevert() public {
        Perp perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
            )
        );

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
        address perpImpl = PERP_FACTORY.perpImplementation();

        vm.expectRevert(IPerpFactory.NotAContract.selector);
        new PerpFactory(address(ACCOUNTING_TOKEN_IMPL), PROTOCOL_FEE_MANAGER, TEST_PERP_GUARD_HOOK, eoa, perpImpl);

        vm.expectRevert(IPerpFactory.NotAContract.selector);
        new PerpFactory(eoa, PROTOCOL_FEE_MANAGER, TEST_PERP_GUARD_HOOK, controllerImpl, perpImpl);

        vm.expectRevert(IPerpFactory.NotAContract.selector);
        new PerpFactory(address(ACCOUNTING_TOKEN_IMPL), PROTOCOL_FEE_MANAGER, TEST_PERP_GUARD_HOOK, controllerImpl, eoa);
    }

    function test_constructor_Reverts_InvalidPerpImplementation() public {
        address controllerImpl = address(new WithdrawalController());
        vm.expectRevert(IPerpFactory.InvalidPerpImplementation.selector);
        new PerpFactory(
            address(ACCOUNTING_TOKEN_IMPL), PROTOCOL_FEE_MANAGER, TEST_PERP_GUARD_HOOK, controllerImpl, controllerImpl
        );
    }

    function test_setPerpImplementation() public {
        address previous = PERP_FACTORY.perpImplementation();
        Perp existing = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
            )
        );
        address next = address(new PerpV2());

        vm.expectEmit(address(PERP_FACTORY));
        emit IPerpFactory.PerpImplementationSet(previous, next);
        vm.prank(CORE_OWNER);
        PERP_FACTORY.setPerpImplementation(next);
        assertEq(PERP_FACTORY.perpImplementation(), next);

        Perp created = Perp(
            PERP_FACTORY.createPerp(
                MAKER_1_HOLDER,
                address(marketGovernor),
                modules,
                EMA_WINDOW,
                LATENCY,
                bytes32("second"),
                openWithdrawalConfig()
            )
        );
        assertEq(_implementation(address(existing)), previous, "deployed market keeps its implementation");
        assertEq(_implementation(address(created)), next, "new market uses the new implementation");
        assertTrue(PERP_FACTORY.perps(address(created)));
        assertEq(created.owner(), MAKER_1_HOLDER);
        assertEq(PerpGuardHook(TEST_PERP_GUARD_HOOK).perps(created.poolId()), address(created));
    }

    function test_setPerpImplementation_Reverts_NotProtocolOwner() public {
        address next = address(new PerpV2());

        vm.prank(PERP_OWNER);
        vm.expectRevert(IPerpFactory.NotProtocolOwner.selector);
        PERP_FACTORY.setPerpImplementation(next);

        // The authority follows ProtocolFeeManager ownership.
        vm.prank(CORE_OWNER);
        PROTOCOL_FEE_MANAGER.transferOwnership(MAKER_1_HOLDER);
        vm.prank(CORE_OWNER);
        vm.expectRevert(IPerpFactory.NotProtocolOwner.selector);
        PERP_FACTORY.setPerpImplementation(next);

        vm.prank(MAKER_1_HOLDER);
        PERP_FACTORY.setPerpImplementation(next);
        assertEq(PERP_FACTORY.perpImplementation(), next);
    }

    function test_setPerpImplementation_Reverts_InvalidImplementation() public {
        address previous = PERP_FACTORY.perpImplementation();
        address proxy = PERP_FACTORY.createPerp(
            PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
        );
        address wrongUUID = address(new WrongUUIDImplementation());

        vm.startPrank(CORE_OWNER);
        vm.expectRevert(IPerpFactory.NotAContract.selector);
        PERP_FACTORY.setPerpImplementation(address(0));
        vm.expectRevert(IPerpFactory.NotAContract.selector);
        PERP_FACTORY.setPerpImplementation(PERP_OWNER);
        vm.expectRevert(IPerpFactory.InvalidPerpImplementation.selector);
        PERP_FACTORY.setPerpImplementation(address(ACCOUNTING_TOKEN_IMPL));
        vm.expectRevert(IPerpFactory.InvalidPerpImplementation.selector);
        PERP_FACTORY.setPerpImplementation(wrongUUID);
        vm.expectRevert(IPerpFactory.InvalidPerpImplementation.selector);
        PERP_FACTORY.setPerpImplementation(proxy);
        vm.stopPrank();

        assertEq(PERP_FACTORY.perpImplementation(), previous);
    }

    function _implementation(address proxy) internal view returns (address) {
        return address(uint160(uint256(vm.load(proxy, ERC1967Utils.IMPLEMENTATION_SLOT))));
    }

    function test_createPerp_Reverts_ZeroGovernor() public {
        vm.expectRevert(Errors.ZeroAddress.selector);
        PERP_FACTORY.createPerp(PERP_OWNER, address(0), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig());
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
