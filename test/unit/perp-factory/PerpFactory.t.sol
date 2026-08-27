// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "../../../src/Perp.sol";
import {PerpFactory} from "../../../src/PerpFactory.sol";
import {WithdrawalController} from "../../../src/WithdrawalController.sol";
import {
    BeaconIndexUnreadable,
    PriceOutsideRange,
    StaleBeaconIndex,
    ZeroAddress
} from "../../../src/libraries/Errors.sol";
import {ConfigurableBeacon, NoIndexBeacon} from "../../mocks/Beacon.sol";
import {PerpGuardHook} from "../../../src/PerpGuardHook.sol";
import {Modules} from "../../../src/libraries/Structs.sol";
import {IBeacon} from "@strobe/beacons/src/interfaces/IBeacon.sol";
import {IFees} from "../../../src/interfaces/modules/IFees.sol";
import {IFunding} from "../../../src/interfaces/modules/IFunding.sol";
import {IMarginRatios} from "../../../src/interfaces/modules/IMarginRatios.sol";
import {IPriceImpact} from "../../../src/interfaces/modules/IPriceImpact.sol";
import {IPricing} from "../../../src/interfaces/modules/IPricing.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {IPerpFactory} from "../../../src/interfaces/IPerpFactory.sol";
import {IdentityBeacon} from "@strobe/beacons/src/core/identity/IdentityBeacon.sol";
import {LibClone} from "@solady/src/utils/LibClone.sol";
import {
    POOL_MANAGER,
    Q96,
    MIN_SQRT_PRICE_X96,
    MAX_SQRT_PRICE_X96,
    TICK_SPACING,
    USDC
} from "../../../src/libraries/Constants.sol";
import {console2} from "forge-std/console2.sol";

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

        // params initialized
        assertEq(perp.owner(), PERP_OWNER);
        assertEq(perp.EMA_WINDOW(), EMA_WINDOW);
        assertEq(perp.LATENCY(), LATENCY);

        // module params initialized
        (
            IBeacon storedBeacon,
            IFees storedFees,
            IFunding storedFunding,
            IMarginRatios storedMarginRatios,
            IPriceImpact storedPriceImpact,
            IPricing storedPricing
        ) = perp.modules();
        assertEq(address(storedBeacon), address(modules.beacon));
        assertEq(address(storedFees), address(modules.fees));
        assertEq(address(storedFunding), address(modules.funding));
        assertEq(address(storedMarginRatios), address(modules.marginRatios));
        assertEq(address(storedPriceImpact), address(modules.priceImpact));
        assertEq(address(storedPricing), address(modules.pricing));

        // misc perp state
        assertEq(address(perp.PROTOCOL_FEE_MANAGER()), address(PROTOCOL_FEE_MANAGER));
        assertEq(perp.protocolFee(), PROTOCOL_FEE);
        assertEq(perp.nextPosId(), 1);

        // last touch timestamp
        assertEq(perp.rates().lastTouch, block.timestamp);

        // currency balances
        address currency0 = Currency.unwrap(perp.CURRENCY_0());
        address currency1 = Currency.unwrap(perp.CURRENCY_1());
        assertEq(currency0.balanceOf(address(POOL_MANAGER)), currency0.totalSupply());
        assertEq(currency1.balanceOf(address(POOL_MANAGER)), currency1.totalSupply());

        // uniswap pool state
        PoolKey memory poolKey = perp.poolKey();
        assertEq(PoolId.unwrap(perp.POOL_ID()), PoolId.unwrap(poolKey.toId()));
        assertEq(address(poolKey.hooks), TEST_PERP_GUARD_HOOK);
        assertEq(address(perp.HOOKS()), TEST_PERP_GUARD_HOOK);
        assertEq(PerpGuardHook(TEST_PERP_GUARD_HOOK).PERP_FACTORY(), address(PERP_FACTORY));
        assertEq(PerpGuardHook(TEST_PERP_GUARD_HOOK).perps(perp.POOL_ID()), address(perp));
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
        vm.expectRevert(IPerpFactory.EmaWindowTooLow.selector);
        PERP_FACTORY.createPerp(
            PERP_OWNER, address(marketGovernor), modules, emaWindow, LATENCY, PERP_SALT, openWithdrawalConfig()
        );
    }

    function test_createPerp_Reverts_StartingPriceTooLow() public {
        uint256 indexX96 = Q96 / 1000001; // slightly less than minimum of 1e-6
        IBeacon beacon = new IdentityBeacon(ecdsaVerifier, indexX96);
        modules.beacon = beacon;

        vm.expectRevert(PriceOutsideRange.selector);
        PERP_FACTORY.createPerp(
            PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
        );
    }

    function test_createPerp_Reverts_StartingPriceTooHigh() public {
        uint256 indexX96 = Q96 * 1000001; // slightly greater than maximum of 1e6
        IBeacon beacon = new IdentityBeacon(ecdsaVerifier, indexX96);
        modules.beacon = beacon;

        vm.expectRevert(PriceOutsideRange.selector);
        PERP_FACTORY.createPerp(
            PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
        );
    }

    function test_createPerp_Reverts_BeaconMissingIndexAbi() public {
        modules.beacon = IBeacon(address(new NoIndexBeacon()));
        vm.expectRevert(BeaconIndexUnreadable.selector);
        PERP_FACTORY.createPerp(
            PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
        );
    }

    function test_createPerp_Reverts_StaleBeacon() public {
        vm.warp(LATENCY + 1 days);
        modules.beacon = new ConfigurableBeacon(INITIAL_INDEX, block.timestamp - LATENCY - 1);
        vm.expectRevert(StaleBeaconIndex.selector);
        PERP_FACTORY.createPerp(
            PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
        );
    }

    function test_createPerp_Reverts_FutureBeaconTimestamp() public {
        modules.beacon = new ConfigurableBeacon(INITIAL_INDEX, block.timestamp + 1);
        vm.expectRevert(StaleBeaconIndex.selector);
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
        assertEq(PoolId.unwrap(perp.POOL_ID()), PoolId.unwrap(predictedPoolKey.toId()));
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
        vm.expectRevert(IPerpFactory.NotAContract.selector);
        new PerpFactory(address(ACCOUNTING_TOKEN_IMPL), PROTOCOL_FEE_MANAGER, TEST_PERP_GUARD_HOOK, makeAddr("EOA"));

        address controllerImpl = address(new WithdrawalController());
        vm.expectRevert(IPerpFactory.NotAContract.selector);
        new PerpFactory(makeAddr("EOA"), PROTOCOL_FEE_MANAGER, TEST_PERP_GUARD_HOOK, controllerImpl);
    }

    function test_createPerp_Reverts_ZeroGovernor() public {
        vm.expectRevert(ZeroAddress.selector);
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
