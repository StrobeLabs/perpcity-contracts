// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {PerpManager} from "../src/PerpManager.sol";

import {BeaconRegistry} from "../src/beacons/BeaconRegistry.sol";
import {OwnableBeacon} from "../src/beacons/ownable/OwnableBeacon.sol";
import {IPerpManager} from "../src/interfaces/IPerpManager.sol";
import {ITimeWeightedAvg} from "../src/interfaces/ITimeWeightedAvg.sol";
import {IBeacon} from "../src/interfaces/beacons/IBeacon.sol";
import {IBeaconRegistry} from "../src/interfaces/beacons/IBeaconRegistry.sol";
import {IFees} from "../src/interfaces/modules/IFees.sol";
import {ILockupPeriod} from "../src/interfaces/modules/ILockupPeriod.sol";
import {IMarginRatios} from "../src/interfaces/modules/IMarginRatios.sol";
import {ISqrtPriceImpactLimit} from "../src/interfaces/modules/ISqrtPriceImpactLimit.sol";
import {SCALE_1E6} from "../src/libraries/Constants.sol";
import "../src/libraries/Constants.sol";
import {SignedMath} from "../src/libraries/SignedMath.sol";
import {UniV4Router} from "../src/libraries/UniV4Router.sol";
import {Fees} from "../src/modules/Fees.sol";
import {Lockup} from "../src/modules/Lockup.sol";
import {MarginRatios} from "../src/modules/MarginRatios.sol";
import {SqrtPriceImpactLimit} from "../src/modules/SqrtPriceImpactLimit.sol";
import {DeployPoolManager} from "./utils/DeployPoolManager.sol";
import {TestnetUSDC} from "./utils/TestnetUSDC.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";
import {ERC20} from "@solady/src/tokens/ERC20.sol";
import {ERC721} from "@solady/src/tokens/ERC721.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {LiquidityMath} from "@uniswap/v4-core/src/libraries/LiquidityMath.sol";
import {Pool} from "@uniswap/v4-core/src/libraries/Pool.sol";
import {SafeCast} from "@uniswap/v4-core/src/libraries/SafeCast.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickBitmap} from "@uniswap/v4-core/src/libraries/TickBitmap.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId, PoolKey} from "@uniswap/v4-core/src/types/PoolId.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {console2} from "forge-std/console2.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {SafeTransferLib} from "solady/utils/SafeTransferLib.sol";
import {Quoter} from "../src/libraries/Quoter.sol";
import {BalanceDelta, toBalanceDelta, BalanceDeltaLibrary} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";

contract PerpManagerTest is DeployPoolManager {
    using SafeCastLib for *;
    using FixedPointMathLib for *;
    using StateLibrary for *;
    using SafeTransferLib for *;

    address public immutable OWNER = makeAddr("owner");
    address public immutable MAKER1 = makeAddr("maker1");
    address public immutable MAKER2 = makeAddr("maker2");
    address public immutable TAKER1 = makeAddr("taker1");
    address public immutable TAKER2 = makeAddr("taker2");

    IPoolManager public poolManager;
    IBeaconRegistry public beaconRegistry;
    PerpManager public perpManager;
    IBeacon public beacon;
    IFees public fees;
    IMarginRatios public marginRatios;
    ILockupPeriod public lockupPeriod;
    ISqrtPriceImpactLimit public sqrtPriceImpactLimit;

    uint256 public constant NUM_100_X96 = 7922816251426433759354395033600;
    uint16 public constant INITIAL_CARDINALITY_CAP = 100;

    function setUp() public {
        poolManager = deployPoolManager();
        deployCodeTo("TestnetUSDC.sol", "", USDC);
        beaconRegistry = new BeaconRegistry(OWNER);
        perpManager = new PerpManager(OWNER, beaconRegistry);

        // TODO: randomize initial data and cardinality cap
        beacon = new OwnableBeacon(OWNER, NUM_100_X96, INITIAL_CARDINALITY_CAP);
        vm.startPrank(OWNER);
        beaconRegistry.registerBeacon(beacon);
        vm.stopPrank();

        fees = new Fees(address(perpManager));
        marginRatios = new MarginRatios();
        lockupPeriod = new Lockup();
        sqrtPriceImpactLimit = new SqrtPriceImpactLimit();
    }

    /* TEST FUNCTIONS */

    function testFuzz_RegisterModules(address caller) public {
        registerModules(caller);
    }

    function test_RegisterModules_Owner() public {
        registerModules(OWNER);
    }

    function testFuzz_SetProtocolFee(address caller, uint24 newProtocolFee) public {
        setProtocolFee(caller, newProtocolFee);
    }

    function test_SetProtocolFee_Owner_InvalidFee() public {
        setProtocolFee(OWNER, perpManager.MAX_PROTOCOL_FEE() + 1);
    }

    function test_SetProtocolFee_Owner_ValidFee() public {
        setProtocolFee(OWNER, perpManager.MAX_PROTOCOL_FEE());
    }

    function testFuzz_CreatePerp(
        address caller,
        address beaconAddr,
        address feesAddr,
        address marginRatiosAddr,
        address lockupPeriodAddr,
        address sqrtPriceImpactLimitAddr,
        uint160 startingSqrtPriceX96
    ) public {
        registerModules(OWNER);
        createPerp(
            caller,
            beaconAddr,
            feesAddr,
            marginRatiosAddr,
            lockupPeriodAddr,
            sqrtPriceImpactLimitAddr,
            startingSqrtPriceX96
        );
    }

    function testFuzz_CreatePerp_CorrectDeployments_BoundedSqrtPriceX96(address caller, uint160 startingSqrtPriceX96)
        public
    {
        console2.log();
        startingSqrtPriceX96 =
            bound(startingSqrtPriceX96, MIN_STARTING_SQRT_PRICE_X96 - 1, MAX_STARTING_SQRT_PRICE_X96 + 1).toUint160();
        console2.log();

        registerModules(OWNER);
        createPerp(
            caller,
            address(beacon),
            address(fees),
            address(marginRatios),
            address(lockupPeriod),
            address(sqrtPriceImpactLimit),
            startingSqrtPriceX96
        );
    }

    function testFuzz_OpenMakerPosition(
        address createPerpCaller,
        uint160 startingSqrtPriceX96,
        address openMakerPosCaller,
        PoolId perpId,
        address holder,
        uint128 margin,
        uint120 liquidity,
        int24 tickLower,
        int24 tickUpper,
        uint128 maxAmt0In,
        uint128 maxAmt1In,
        uint256 balance,
        uint256 allowance
    ) public {
        vm.assume(createPerpCaller != address(perpManager));
        vm.assume(openMakerPosCaller != address(perpManager));

        console2.log();
        startingSqrtPriceX96 = bound(startingSqrtPriceX96, MIN_STARTING_SQRT_PRICE_X96 - 1, MAX_STARTING_SQRT_PRICE_X96 + 1).toUint160();
        console2.log();

        registerModules(OWNER);
        createPerp(
            createPerpCaller,
            address(beacon),
            address(fees),
            address(marginRatios),
            address(lockupPeriod),
            address(sqrtPriceImpactLimit),
            startingSqrtPriceX96
        );

        deal(USDC, openMakerPosCaller, balance);
        vm.prank(openMakerPosCaller);
        ERC20(USDC).approve(address(perpManager), allowance);
        openMakerPosition(
            openMakerPosCaller, perpId, holder, margin, liquidity, tickLower, tickUpper, maxAmt0In, maxAmt1In
        );
    }

    function testFuzz_OpenMakerPosition_CorrectPerp(
        address createPerpCaller,
        uint160 startingSqrtPriceX96,
        address openMakerPosCaller,
        address holder,
        uint128 margin,
        uint120 liquidity,
        int24 tickLower,
        int24 tickUpper,
        uint128 maxAmt0In,
        uint128 maxAmt1In,
        uint256 balance,
        uint256 allowance
    ) public {
        vm.assume(createPerpCaller != address(perpManager));
        vm.assume(openMakerPosCaller != address(perpManager));

        console2.log();
        startingSqrtPriceX96 = bound(startingSqrtPriceX96, MIN_STARTING_SQRT_PRICE_X96 - 1, MAX_STARTING_SQRT_PRICE_X96 + 1).toUint160();
        console2.log();

        registerModules(OWNER);
        PoolId perpId = createPerp(
            createPerpCaller,
            address(beacon),
            address(fees),
            address(marginRatios),
            address(lockupPeriod),
            address(sqrtPriceImpactLimit),
            startingSqrtPriceX96
        );

        deal(USDC, openMakerPosCaller, balance);
        vm.prank(openMakerPosCaller);
        ERC20(USDC).approve(address(perpManager), allowance);
        openMakerPosition(
            openMakerPosCaller, perpId, holder, margin, liquidity, tickLower, tickUpper, maxAmt0In, maxAmt1In
        );
    }

    function testFuzz_OpenMakerPosition_CorrectPerp_BoundedParams(
        address createPerpCaller,
        uint160 startingSqrtPriceX96,
        address openMakerPosCaller,
        address holder,
        uint120 liquidity,
        int24 tickLower,
        int24 tickUpper,
        uint128 maxAmt0In,
        uint128 maxAmt1In,
        uint24 marginRatio
    ) public {
        vm.assume(createPerpCaller != address(perpManager));
        vm.assume(openMakerPosCaller != address(perpManager));

        console2.log();

        startingSqrtPriceX96 = bound(startingSqrtPriceX96, MIN_STARTING_SQRT_PRICE_X96 - 1, MAX_STARTING_SQRT_PRICE_X96 + 1).toUint160();

        registerModules(OWNER);
        PoolId perpId = createPerp(
            createPerpCaller,
            address(beacon),
            address(fees),
            address(marginRatios),
            address(lockupPeriod),
            address(sqrtPriceImpactLimit),
            startingSqrtPriceX96
        );

        tickLower = bound(
            tickLower, TickMath.minUsableTick(TICK_SPACING), TickMath.maxUsableTick(TICK_SPACING) - TICK_SPACING
        ).toInt24();
        tickLower = (tickLower / TICK_SPACING) * TICK_SPACING;
        tickUpper = bound(tickUpper, tickLower + TICK_SPACING, TickMath.maxUsableTick(TICK_SPACING)).toInt24();
        tickUpper = (tickUpper / TICK_SPACING) * TICK_SPACING;

        (uint256 amount0, uint256 amount1) = LiquidityAmounts.getAmountsForLiquidity(
            startingSqrtPriceX96,
            TickMath.getSqrtPriceAtTick(tickLower),
            TickMath.getSqrtPriceAtTick(tickUpper),
            liquidity
        );
        amount0 += 1;
        amount1 += 1;
        if (amount0 > type(int128).min.abs()) amount0 = type(int128).min.abs();
        if (amount1 > type(int128).min.abs()) amount1 = type(int128).min.abs();
        maxAmt0In = bound(maxAmt0In, amount0, type(uint128).max).toUint128();
        maxAmt1In = bound(maxAmt1In, amount1, type(uint128).max).toUint128();

        uint256 priceX96 = startingSqrtPriceX96.fullMulDiv(startingSqrtPriceX96, UINT_Q96);
        uint256 notional = amount0.fullMulDiv(priceX96, UINT_Q96) + amount1;

        IMarginRatios.MarginRatios memory mrs = IMarginRatios(marginRatios).marginRatios(cfg(perpId), true);
        marginRatio = bound(marginRatio, mrs.min - 1, mrs.max + 1).toUint24();
        uint256 margin256 = marginRatio.fullMulDiv(notional, SCALE_1E6);

        // TODO: this causes lots of reverts as it likely creates invalid margin ratio - fix success %
        if (margin256 > type(uint128).max) margin256 = type(uint128).max;
        uint128 margin = margin256.toUint128();

        uint256 balance = margin;
        uint256 allowance = margin;

        console2.log();

        deal(USDC, openMakerPosCaller, balance);
        vm.prank(openMakerPosCaller);
        ERC20(USDC).approve(address(perpManager), allowance);
        openMakerPosition(
            openMakerPosCaller, perpId, holder, margin, liquidity, tickLower, tickUpper, maxAmt0In, maxAmt1In
        );
    }

    function testFuzz_OpenTakerPosition(
        address createPerpCaller,
        uint160 startingSqrtPriceX96,
        address openTakerPosCaller,
        PoolId perpId,
        address holder,
        bool isLong,
        uint128 margin,
        uint24 marginRatio,
        uint128 unspecifiedAmountLimit,
        uint256 balance,
        uint256 allowance
    ) public {
        vm.assume(createPerpCaller != address(perpManager));
        vm.assume(openTakerPosCaller != address(perpManager));

        console2.log();
        startingSqrtPriceX96 = bound(startingSqrtPriceX96, MIN_STARTING_SQRT_PRICE_X96 - 1, MAX_STARTING_SQRT_PRICE_X96 + 1).toUint160();
        console2.log();

        registerModules(OWNER);
        createPerp(
            createPerpCaller,
            address(beacon),
            address(fees),
            address(marginRatios),
            address(lockupPeriod),
            address(sqrtPriceImpactLimit),
            startingSqrtPriceX96
        );

        deal(USDC, openTakerPosCaller, balance);
        vm.prank(openTakerPosCaller);
        ERC20(USDC).approve(address(perpManager), allowance);
        openTakerPosition(openTakerPosCaller, perpId, holder, isLong, margin, marginRatio, unspecifiedAmountLimit);
    }

    function testFuzz_OpenTakerPosition_CorrectPerp(
        address createPerpCaller,
        uint160 startingSqrtPriceX96,
        address openTakerPosCaller,
        address holder,
        bool isLong,
        uint128 margin,
        uint24 marginRatio,
        uint128 unspecifiedAmountLimit,
        uint256 balance,
        uint256 allowance
    ) public {
        vm.assume(createPerpCaller != address(perpManager));
        vm.assume(openTakerPosCaller != address(perpManager));

        console2.log();
        startingSqrtPriceX96 = bound(startingSqrtPriceX96, MIN_STARTING_SQRT_PRICE_X96 - 1, MAX_STARTING_SQRT_PRICE_X96 + 1).toUint160();
        console2.log();

        registerModules(OWNER);
        PoolId perpId = createPerp(
            createPerpCaller,
            address(beacon),
            address(fees),
            address(marginRatios),
            address(lockupPeriod),
            address(sqrtPriceImpactLimit),
            startingSqrtPriceX96
        );

        console2.log("Opening taker position");
        console2.log("Is long:", isLong);
        console2.log("Margin: %6e", margin);
        console2.log("Margin ratio: %6e", marginRatio);
        console2.log("Unspecified amount limit: %6e", unspecifiedAmountLimit);

        deal(USDC, openTakerPosCaller, balance);
        vm.prank(openTakerPosCaller);
        ERC20(USDC).approve(address(perpManager), allowance);
        openTakerPosition(
            openTakerPosCaller, perpId, holder, isLong, margin, marginRatio, unspecifiedAmountLimit
        );
    }

    function testFuzz_OpenTakerPosition_CorrectPerp_MakerPositionOpened_o(
        address createPerpCaller,
        uint160 startingSqrtPriceX96,
        address openMakerPosCaller,
        address makerHolder,
        uint120 makerLiquidity,
        int24 makerTickLower,
        int24 makerTickUpper,
        uint24 makerMarginRatio,
        address openTakerPosCaller,
        address takerHolder,
        bool takerIsLong,
        uint128 takerMargin,
        uint24 takerMarginRatio,
        uint128 takerUnspecifiedAmountLimit,
        uint256 takerBalance,
        uint256 takerAllowance
    ) public {
        vm.assume(createPerpCaller != address(perpManager));
        vm.assume(openMakerPosCaller != address(perpManager));
        vm.assume(openTakerPosCaller != address(perpManager));

        console2.log();

        startingSqrtPriceX96 = bound(startingSqrtPriceX96, MIN_STARTING_SQRT_PRICE_X96 - 1, MAX_STARTING_SQRT_PRICE_X96 + 1).toUint160();

        registerModules(OWNER);
        PoolId perpId = createPerp(
            createPerpCaller,
            address(beacon),
            address(fees),
            address(marginRatios),
            address(lockupPeriod),
            address(sqrtPriceImpactLimit),
            startingSqrtPriceX96
        );

        makerTickLower = bound(
            makerTickLower, TickMath.getTickAtSqrtPrice(MIN_STARTING_SQRT_PRICE_X96) - TICK_SPACING, TickMath.getTickAtSqrtPrice(startingSqrtPriceX96) - TICK_SPACING
        ).toInt24();
        makerTickLower = (makerTickLower / TICK_SPACING) * TICK_SPACING;
        makerTickUpper = bound(makerTickUpper, TickMath.getTickAtSqrtPrice(startingSqrtPriceX96) + TICK_SPACING, TickMath.getTickAtSqrtPrice(MAX_STARTING_SQRT_PRICE_X96) + TICK_SPACING).toInt24();
        makerTickUpper = (makerTickUpper / TICK_SPACING) * TICK_SPACING;

        (uint256 amount0, uint256 amount1) = LiquidityAmounts.getAmountsForLiquidity(
            startingSqrtPriceX96,
            TickMath.getSqrtPriceAtTick(makerTickLower),
            TickMath.getSqrtPriceAtTick(makerTickUpper),
            makerLiquidity
        );
        amount0 += 1;
        amount1 += 1;

        uint256 priceX96 = startingSqrtPriceX96.fullMulDiv(startingSqrtPriceX96, UINT_Q96);
        uint256 notional = amount0.fullMulDiv(priceX96, UINT_Q96) + amount1;

        IMarginRatios.MarginRatios memory makerMrs = IMarginRatios(marginRatios).marginRatios(cfg(perpId), true);
        makerMarginRatio = bound(makerMarginRatio, makerMrs.min - 1, makerMrs.max + 1).toUint24();
        uint256 makerMargin256 = makerMarginRatio.fullMulDiv(notional, SCALE_1E6);

        // TODO: this causes lots of reverts as it likely creates invalid margin ratio - fix success %
        if (makerMargin256 > type(uint128).max || makerMargin256 < MIN_OPENING_MARGIN) {
            makerMargin256 = bound(makerMargin256, MIN_OPENING_MARGIN, type(uint64).max);
            makerLiquidity = LiquidityAmounts.getLiquidityForAmount1(TickMath.getSqrtPriceAtTick(makerTickLower), TickMath.getSqrtPriceAtTick(makerTickUpper), makerMargin256).toUint120();
        }
        uint128 makerMargin = makerMargin256.toUint128();

        uint128 makerMaxAmt0In = type(uint128).max;
        uint128 makerMaxAmt1In = type(uint128).max;

        uint256 makerBalance = makerMargin;
        uint256 makerAllowance = makerMargin;

        console2.log();

        deal(USDC, openMakerPosCaller, makerBalance);
        vm.prank(openMakerPosCaller);
        ERC20(USDC).approve(address(perpManager), makerAllowance);
        openMakerPosition(
            openMakerPosCaller, perpId, makerHolder, makerMargin, makerLiquidity, makerTickLower, makerTickUpper, makerMaxAmt0In, makerMaxAmt1In
        );

        uint256 priceLowerX96 = sqrtPriceX96ToPriceX96(TickMath.getSqrtPriceAtTick(makerTickLower));
        uint256 priceUpperX96 = sqrtPriceX96ToPriceX96(TickMath.getSqrtPriceAtTick(makerTickUpper));

        console2.log("createPerpCaller", createPerpCaller);
        console2.log("startingSqrtPriceX96", startingSqrtPriceX96);
        console2.log("openMakerPosCaller", openMakerPosCaller);
        console2.log("makerHolder", makerHolder);
        console2.log("makerLiquidity", makerLiquidity);
        console2.log("makerTickLower", makerTickLower);
        console2.log("makerTickUpper", makerTickUpper);
        console2.log("price lower %6e", x96toE6(priceLowerX96));
        console2.log("price upper %6e", x96toE6(priceUpperX96));
        console2.log("current price %6e", x96toE6(priceX96));
        console2.log("makerMaxAmt0In", makerMaxAmt0In);
        console2.log("makerMaxAmt1In", makerMaxAmt1In);
        console2.log("makerMarginRatio", makerMarginRatio);
        console2.log("openTakerPosCaller", openTakerPosCaller);
        console2.log("takerHolder", takerHolder);
        console2.log("takerIsLong", takerIsLong);
        console2.log("takerMargin", takerMargin);
        console2.log("takerMarginRatio", takerMarginRatio);
        console2.log("takerUnspecifiedAmountLimit", takerUnspecifiedAmountLimit);
        console2.log("takerBalance", takerBalance);
        console2.log("takerAllowance", takerAllowance);
        console2.log();

        deal(USDC, openTakerPosCaller, takerBalance);
        vm.prank(openTakerPosCaller);
        ERC20(USDC).approve(address(perpManager), takerAllowance);
        openTakerPosition(
            openTakerPosCaller, perpId, takerHolder, takerIsLong, takerMargin, takerMarginRatio, takerUnspecifiedAmountLimit
        );
    }

    function testFuzz_OpenTakerPosition_CorrectPerp_MakerPositionOpened_BoundedParams(
        address createPerpCaller,
        uint160 startingSqrtPriceX96,
        address openMakerPosCaller,
        address makerHolder,
        uint120 makerLiquidity,
        int24 makerTickLower,
        int24 makerTickUpper,
        uint24 makerMarginRatio,
        address openTakerPosCaller,
        address takerHolder,
        bool takerIsLong,
        uint128 takerMargin,
        uint24 takerMarginRatio
    ) public {
        vm.assume(createPerpCaller != address(perpManager));
        vm.assume(openMakerPosCaller != address(perpManager));
        vm.assume(openTakerPosCaller != address(perpManager));

        console2.log();

        startingSqrtPriceX96 = bound(startingSqrtPriceX96, MIN_STARTING_SQRT_PRICE_X96 - 1, MAX_STARTING_SQRT_PRICE_X96 + 1).toUint160();

        registerModules(OWNER);
        PoolId perpId = createPerp(
            createPerpCaller,
            address(beacon),
            address(fees),
            address(marginRatios),
            address(lockupPeriod),
            address(sqrtPriceImpactLimit),
            startingSqrtPriceX96
        );

        (uint160 startingSqrtPriceX96Check, int24 startingTickCheck,,) = poolManager.getSlot0(perpId);
        console2.log("startingSqrtPriceCheck %6e", x96toE6(sqrtPriceX96ToPriceX96(startingSqrtPriceX96Check)));
        console2.log("startingTickCheck", startingTickCheck);

        makerTickLower = bound(
            makerTickLower, TickMath.getTickAtSqrtPrice(MIN_STARTING_SQRT_PRICE_X96) - TICK_SPACING, TickMath.getTickAtSqrtPrice(startingSqrtPriceX96) - TICK_SPACING
        ).toInt24();
        makerTickLower = (makerTickLower / TICK_SPACING) * TICK_SPACING;
        makerTickUpper = bound(makerTickUpper, TickMath.getTickAtSqrtPrice(startingSqrtPriceX96) + TICK_SPACING, TickMath.getTickAtSqrtPrice(MAX_STARTING_SQRT_PRICE_X96) + TICK_SPACING).toInt24();
        makerTickUpper = (makerTickUpper / TICK_SPACING) * TICK_SPACING;

        (uint256 amount0, uint256 amount1) = LiquidityAmounts.getAmountsForLiquidity(
            startingSqrtPriceX96,
            TickMath.getSqrtPriceAtTick(makerTickLower),
            TickMath.getSqrtPriceAtTick(makerTickUpper),
            makerLiquidity
        );
        amount0 += 1;
        amount1 += 1;

        uint256 priceX96 = startingSqrtPriceX96.fullMulDiv(startingSqrtPriceX96, UINT_Q96);
        uint256 notional = amount0.fullMulDiv(priceX96, UINT_Q96) + amount1;

        IMarginRatios.MarginRatios memory makerMrs = IMarginRatios(marginRatios).marginRatios(cfg(perpId), true);
        makerMarginRatio = bound(makerMarginRatio, makerMrs.min - 1, makerMrs.max + 1).toUint24();
        uint256 makerMargin256 = makerMarginRatio.fullMulDiv(notional, SCALE_1E6);

        // TODO: this causes lots of reverts as it likely creates invalid margin ratio - fix success %
        if (makerMargin256 > type(uint128).max || makerMargin256 < MIN_OPENING_MARGIN) {
            makerMargin256 = bound(makerMargin256, MIN_OPENING_MARGIN, type(uint64).max);
            makerLiquidity = LiquidityAmounts.getLiquidityForAmount1(TickMath.getSqrtPriceAtTick(makerTickLower), TickMath.getSqrtPriceAtTick(makerTickUpper), makerMargin256).toUint120();
        }
        uint128 makerMargin = makerMargin256.toUint128();

        uint128 makerMaxAmt0In = type(uint128).max;
        uint128 makerMaxAmt1In = type(uint128).max;

        uint256 makerBalance = makerMargin;
        uint256 makerAllowance = makerMargin;

        console2.log();

        deal(USDC, openMakerPosCaller, makerBalance);
        vm.prank(openMakerPosCaller);
        ERC20(USDC).approve(address(perpManager), makerAllowance);
        openMakerPosition(
            openMakerPosCaller, perpId, makerHolder, makerMargin, makerLiquidity, makerTickLower, makerTickUpper, makerMaxAmt0In, makerMaxAmt1In
        );

        uint160 sqrtPriceLowerX96 = TickMath.getSqrtPriceAtTick(makerTickLower);
        uint160 sqrtPriceUpperX96 = TickMath.getSqrtPriceAtTick(makerTickUpper);
        uint256 priceLowerX96 = sqrtPriceX96ToPriceX96(sqrtPriceLowerX96);
        uint256 priceUpperX96 = sqrtPriceX96ToPriceX96(sqrtPriceUpperX96);

        // console2.log("createPerpCaller", createPerpCaller);
        // console2.log("startingSqrtPriceX96", startingSqrtPriceX96);
        // console2.log("openMakerPosCaller", openMakerPosCaller);
        // console2.log("makerHolder", makerHolder);
        console2.log("makerLiquidity", makerLiquidity);
        console2.log("makerTickLower", makerTickLower);
        console2.log("makerTickUpper", makerTickUpper);
        console2.log("price lower %6e", x96toE6(priceLowerX96));
        console2.log("price upper %6e", x96toE6(priceUpperX96));
        console2.log("current price %6e", x96toE6(priceX96));
        // console2.log("makerMaxAmt0In", makerMaxAmt0In);
        // console2.log("makerMaxAmt1In", makerMaxAmt1In);
        // console2.log("makerMarginRatio", makerMarginRatio);
        // console2.log("openTakerPosCaller", openTakerPosCaller);
        // console2.log("takerHolder", takerHolder);
        // console2.log("takerIsLong", takerIsLong);
        // console2.log("takerMargin", takerMargin);
        // console2.log("takerLevX96", takerLevX96);
        // console2.log("takerUnspecifiedAmountLimit", takerUnspecifiedAmountLimit);
        // console2.log("takerBalance", takerBalance);
        // console2.log("takerAllowance", takerAllowance);
        console2.log("pool liquidity", poolManager.getLiquidity(perpId));
        console2.log();

        uint128 poolLiquidity = poolManager.getLiquidity(perpId);
        console2.log("poolLiquidity %6e", poolLiquidity);

        uint256 sqrtPriceImpactLimitX96;
        if (cfg(perpId).creator == address(0)) {
            if (takerIsLong) {
                sqrtPriceImpactLimitX96 = TickMath.MAX_SQRT_PRICE - 1;
            } else {
                sqrtPriceImpactLimitX96 = TickMath.MIN_SQRT_PRICE + 1;
            }
        } else {
            sqrtPriceImpactLimitX96 = sqrtPriceLimitX96(perpId, !takerIsLong);
        }
        console2.log("sqrtPriceImpactLimit before %6e", x96toE6(sqrtPriceImpactLimitX96));

        console2.log("takerIsLong", takerIsLong);
        console2.log("sqrtPriceLower %6e", x96toE6(sqrtPriceLowerX96));
        console2.log("sqrtPriceUpper %6e", x96toE6(sqrtPriceUpperX96));
        if (takerIsLong) {
            if (sqrtPriceImpactLimitX96 > sqrtPriceUpperX96) sqrtPriceImpactLimitX96 = sqrtPriceUpperX96;
        } else {
            if (sqrtPriceImpactLimitX96 < sqrtPriceLowerX96) sqrtPriceImpactLimitX96 = sqrtPriceLowerX96;
        }
        console2.log("sqrtPriceImpactLimit after %6e", x96toE6(sqrtPriceImpactLimitX96));

        console2.log("startingSqrtPriceX96 %6e", x96toE6(startingSqrtPriceX96));
        uint256 sqrtPriceDiffX96 = (sqrtPriceImpactLimitX96.toInt256() - startingSqrtPriceX96.toInt256()).abs();
        console2.log("sqrtPriceDiffX96 %6e", x96toE6(sqrtPriceDiffX96));
        uint256 maxNotional = poolLiquidity.fullMulDiv(sqrtPriceDiffX96, UINT_Q96);
        if (maxNotional > 1e6) maxNotional -= 1e6;
        console2.log("maxNotional %6e", maxNotional);
    
        IMarginRatios.MarginRatios memory takerMrs = IMarginRatios(marginRatios).marginRatios(cfg(perpId), false);
        takerMarginRatio = bound(takerMarginRatio, takerMrs.min - 1, takerMrs.max + 1).toUint24();
        console2.log("margin ratio %6e", takerMarginRatio);

        takerMargin = bound(takerMargin, MIN_OPENING_MARGIN - 1, type(uint64).max).toUint128();
        console2.log("margin before %6e", takerMargin);

        console2.log("notionl before %6e", takerMargin.fullMulDiv(SCALE_1E6, takerMarginRatio));
        if (takerMargin.fullMulDiv(SCALE_1E6, takerMarginRatio) > maxNotional) {
            // TODO: make a bound
            takerMargin = maxNotional.fullMulDiv(takerMarginRatio, SCALE_1E6).toUint128();
        }
        console2.log("margin after %6e", takerMargin);
        console2.log("notionl after %6e", takerMargin.fullMulDiv(SCALE_1E6, takerMarginRatio));


        uint256 takerBalance = takerMargin;
        uint256 takerAllowance = takerMargin;

        uint128 takerUnspecifiedAmountLimit;
        if (takerIsLong) {
            takerUnspecifiedAmountLimit = 0;
        } else {
            takerUnspecifiedAmountLimit = type(uint128).max;
        }

        deal(USDC, openTakerPosCaller, takerBalance);
        vm.prank(openTakerPosCaller);
        ERC20(USDC).approve(address(perpManager), takerAllowance);
        openTakerPosition(
            openTakerPosCaller, perpId, takerHolder, takerIsLong, takerMargin, takerMarginRatio, takerUnspecifiedAmountLimit
        );
    }

    /* UNIT ACTIONS */

    function registerModules(address caller) internal {
        bool isOwner = caller == OWNER;

        bool feesRegisteredBefore = perpManager.isFeesRegistered(fees);
        bool marginRatiosRegisteredBefore = perpManager.isMarginRatiosRegistered(marginRatios);
        bool lockupPeriodRegisteredBefore = perpManager.isLockupPeriodRegistered(lockupPeriod);
        bool sqrtPriceImpactLimitRegisteredBefore = perpManager.isSqrtPriceImpactLimitRegistered(sqrtPriceImpactLimit);

        vm.startPrank(caller);

        if (!isOwner) vm.expectRevert(Ownable.Unauthorized.selector);
        else if (feesRegisteredBefore) vm.expectRevert(IPerpManager.ModuleAlreadyRegistered.selector);
        perpManager.registerFeesModule(fees);

        if (!isOwner) vm.expectRevert(Ownable.Unauthorized.selector);
        else if (marginRatiosRegisteredBefore) vm.expectRevert(IPerpManager.ModuleAlreadyRegistered.selector);
        perpManager.registerMarginRatiosModule(marginRatios);

        if (!isOwner) vm.expectRevert(Ownable.Unauthorized.selector);
        else if (lockupPeriodRegisteredBefore) vm.expectRevert(IPerpManager.ModuleAlreadyRegistered.selector);
        perpManager.registerLockupPeriodModule(lockupPeriod);

        if (!isOwner) vm.expectRevert(Ownable.Unauthorized.selector);
        else if (sqrtPriceImpactLimitRegisteredBefore) vm.expectRevert(IPerpManager.ModuleAlreadyRegistered.selector);
        perpManager.registerSqrtPriceImpactLimitModule(sqrtPriceImpactLimit);

        vm.stopPrank();

        bool feesRegisteredAfter = perpManager.isFeesRegistered(fees);
        bool marginRatiosRegisteredAfter = perpManager.isMarginRatiosRegistered(marginRatios);
        bool lockupPeriodRegisteredAfter = perpManager.isLockupPeriodRegistered(lockupPeriod);
        bool sqrtPriceImpactLimitRegisteredAfter = perpManager.isSqrtPriceImpactLimitRegistered(sqrtPriceImpactLimit);

        assertEq(feesRegisteredAfter, isOwner || feesRegisteredBefore);
        assertEq(marginRatiosRegisteredAfter, isOwner || marginRatiosRegisteredBefore);
        assertEq(lockupPeriodRegisteredAfter, isOwner || lockupPeriodRegisteredBefore);
        assertEq(sqrtPriceImpactLimitRegisteredAfter, isOwner || sqrtPriceImpactLimitRegisteredBefore);

        if (isOwner) {
            if (feesRegisteredBefore) console2.log("Module registration reverted: Fees already registered");
            else console2.log("Fees registered:", address(fees));
            if (marginRatiosRegisteredBefore) {
                console2.log("Module registration reverted: Margin ratios already registered");
            } else {
                console2.log("Margin ratios registered:", address(marginRatios));
            }
            if (lockupPeriodRegisteredBefore) {
                console2.log("Module registration reverted: Lockup period already registered");
            } else {
                console2.log("Lockup period registered:", address(lockupPeriod));
            }
            if (sqrtPriceImpactLimitRegisteredBefore) {
                console2.log("Module registration reverted: Sqrt price impact limit already registered");
            } else {
                console2.log("Sqrt price impact limit registered:", address(sqrtPriceImpactLimit));
            }
        } else {
            console2.log("Module registration reverted: caller not owner");
        }
    }

    function setProtocolFee(address caller, uint24 newProtocolFee) internal {
        bool isOwner = caller == OWNER;
        uint24 protocolFeeBefore = perpManager.protocolFee();
        bool feeTooLarge = newProtocolFee > perpManager.MAX_PROTOCOL_FEE();

        vm.startPrank(caller);
        if (!isOwner) vm.expectRevert(Ownable.Unauthorized.selector);
        else if (feeTooLarge) vm.expectRevert(IPerpManager.FeeTooLarge.selector);
        perpManager.setProtocolFee(newProtocolFee);
        vm.stopPrank();

        uint24 protocolFeeAfter = perpManager.protocolFee();
        if (!isOwner || feeTooLarge) assertEq(protocolFeeAfter, protocolFeeBefore);
        else assertEq(protocolFeeAfter, newProtocolFee);
    }

    function collectProtocolFees() internal {
        // TODO
    }

    function increaseCardinalityCap() internal {
        // TODO
    }

    function createPerp(
        address caller,
        address beaconAddr,
        address feesAddr,
        address marginRatiosAddr,
        address lockupPeriodAddr,
        address sqrtPriceImpactLimitAddr,
        uint160 startingSqrtPriceX96
    ) internal returns (PoolId perpId) {
        uint256 perpManagerBalanceBefore = ERC20(USDC).balanceOf(address(perpManager));

        vm.startPrank(caller);

        createPerpExpectReverts(
            caller,
            beaconAddr,
            feesAddr,
            marginRatiosAddr,
            lockupPeriodAddr,
            sqrtPriceImpactLimitAddr,
            startingSqrtPriceX96
        );

        perpId = perpManager.createPerp(
            IPerpManager.CreatePerpParams({
                beacon: beaconAddr,
                fees: IFees(feesAddr),
                marginRatios: IMarginRatios(marginRatiosAddr),
                lockupPeriod: ILockupPeriod(lockupPeriodAddr),
                sqrtPriceImpactLimit: ISqrtPriceImpactLimit(sqrtPriceImpactLimitAddr),
                startingSqrtPriceX96: startingSqrtPriceX96
            })
        );
        if (PoolId.unwrap(perpId) != bytes32(0)) {
            console2.log("Perp created");
            console2.logBytes32(PoolId.unwrap(perpId));
        }

        vm.stopPrank();

        if (PoolId.unwrap(perpId) != bytes32(0)) {
            {
                (uint160 sqrtPriceX96, int24 tick, uint24 protocolFee, uint24 lpFee) = poolManager.getSlot0(perpId);

                assertEq(sqrtPriceX96, startingSqrtPriceX96);
                assertEq(tick, TickMath.getTickAtSqrtPrice(startingSqrtPriceX96));
                assertEq(protocolFee, 0);
                assertEq(lpFee, 0);
            }

            IPerpManager.PerpConfig memory perpConfig = cfg(perpId);

            assertEq(perpConfig.key.fee, 0);
            assertEq(perpConfig.key.tickSpacing, TICK_SPACING);
            assertEq(address(perpConfig.key.hooks), address(0));

            assertEq(perpConfig.creator, caller);
            assertEq(perpConfig.beacon, beaconAddr);
            assertEq(address(perpConfig.fees), address(feesAddr));
            assertEq(address(perpConfig.marginRatios), address(marginRatiosAddr));
            assertEq(address(perpConfig.lockupPeriod), address(lockupPeriodAddr));
            assertEq(address(perpConfig.sqrtPriceImpactLimit), address(sqrtPriceImpactLimitAddr));

            assertEq(perpManager.timeWeightedAvgSqrtPriceX96(perpId, TWAVG_WINDOW), startingSqrtPriceX96);
            assertEq(perpManager.fundingPerSecondX96(perpId), 0);
            assertEq(perpManager.utilFeePerSecX96(perpId), 0);
            assertEq(perpManager.insurance(perpId), 0);
            (uint128 longOI, uint128 shortOI) = perpManager.takerOpenInterest(perpId);
            assertEq(longOI, 0);
            assertEq(shortOI, 0);

            assertEq(ERC20(USDC).balanceOf(address(perpManager)), perpManagerBalanceBefore);
            assertEq(ERC20(USDC).balanceOf(address(perpConfig.vault)), 0);

            ERC20 currency0 = ERC20(address(Currency.unwrap(perpConfig.key.currency0)));
            ERC20 currency1 = ERC20(address(Currency.unwrap(perpConfig.key.currency1)));
            uint256 currency0Supply = currency0.totalSupply();
            uint256 currency1Supply = currency1.totalSupply();

            assertEq(currency0.balanceOf(address(poolManager)), currency0Supply);
            assertEq(currency1.balanceOf(address(poolManager)), currency1Supply);

            assertEq(poolManager.balanceOf(address(perpManager), perpConfig.key.currency0.toId()), currency0Supply);
            assertEq(poolManager.balanceOf(address(perpManager), perpConfig.key.currency1.toId()), currency1Supply);
        }
    }

    function createPerpExpectReverts(
        address caller,
        address beaconAddr,
        address feesAddr,
        address marginRatiosAddr,
        address lockupPeriodAddr,
        address sqrtPriceImpactLimitAddr,
        uint160 startingSqrtPriceX96
    ) internal {
        bool beaconRegistered = beaconRegistry.isBeaconRegistered(IBeacon(beaconAddr));
        bool feesRegistered = perpManager.isFeesRegistered(IFees(feesAddr));
        bool marginRatiosRegistered = perpManager.isMarginRatiosRegistered(IMarginRatios(marginRatiosAddr));
        bool lockupPeriodRegistered = perpManager.isLockupPeriodRegistered(ILockupPeriod(lockupPeriodAddr));
        bool sqrtPriceImpactLimitRegistered =
            perpManager.isSqrtPriceImpactLimitRegistered(ISqrtPriceImpactLimit(sqrtPriceImpactLimitAddr));

        if (!beaconRegistered) {
            vm.expectRevert(IPerpManager.BeaconNotRegistered.selector);
            console2.log("Perp creation reverted: Beacon not registered");
            console2.log("Beacon entered:", address(beaconAddr));
        } else if (!feesRegistered) {
            vm.expectRevert(IPerpManager.FeesNotRegistered.selector);
            console2.log("Perp creation reverted: Fees not registered");
            console2.log("Fees entered:", address(feesAddr));
        } else if (!marginRatiosRegistered) {
            vm.expectRevert(IPerpManager.MarginRatiosNotRegistered.selector);
            console2.log("Perp creation reverted: Margin ratios not registered");
            console2.log("Margin ratios entered:", address(marginRatiosAddr));
        } else if (!lockupPeriodRegistered) {
            vm.expectRevert(IPerpManager.LockupPeriodNotRegistered.selector);
            console2.log("Perp creation reverted: Lockup period not registered");
            console2.log("Lockup period entered:", address(lockupPeriodAddr));
        } else if (!sqrtPriceImpactLimitRegistered) {
            vm.expectRevert(IPerpManager.SqrtPriceImpactLimitNotRegistered.selector);
            console2.log("Perp creation reverted: Sqrt price impact limit not registered");
            console2.log("Sqrt price impact limit entered:", address(sqrtPriceImpactLimitAddr));
        } else if (startingSqrtPriceX96 < MIN_STARTING_SQRT_PRICE_X96) {
            vm.expectRevert(IPerpManager.StartingSqrtPriceTooLow.selector);
            console2.log("Perp creation reverted: Starting sqrt price too low");
            console2.log("Starting sqrt price entered:", startingSqrtPriceX96);
            console2.log("Min starting sqrt price:", MIN_STARTING_SQRT_PRICE_X96);
        } else if (startingSqrtPriceX96 > MAX_STARTING_SQRT_PRICE_X96) {
            vm.expectRevert(IPerpManager.StartingSqrtPriceTooHigh.selector);
            console2.log("Perp creation reverted: Starting sqrt price too high");
            console2.log("Starting sqrt price entered:", startingSqrtPriceX96);
            console2.log("Max starting sqrt price:", MAX_STARTING_SQRT_PRICE_X96);
        }
    }

    function updateBeacon() internal {
        // TODO
    }

    function openMakerPosition(
        address caller,
        PoolId perpId,
        address holder,
        uint128 margin,
        uint120 liquidity,
        int24 tickLower,
        int24 tickUpper,
        uint128 maxAmt0In,
        uint128 maxAmt1In
    ) internal returns (uint256 posId) {
        vm.startPrank(caller);

        uint256 perpManagerBalanceBefore;
        uint256 callerBalanceBefore;
        uint256 perpVaultBalanceBefore;
        uint256 lockupPeriodBefore;
        uint256 timestampBefore;
        uint256 twAvgSqrtPriceBeforeX96;
        uint256 utilFeePerSecBefore;
        uint128 insuranceBefore;
        uint128 longOIBefore;
        uint128 shortOIBefore;
        if (cfg(perpId).creator != address(0)) {
            perpManagerBalanceBefore = ERC20(USDC).balanceOf(address(perpManager));
            callerBalanceBefore = ERC20(USDC).balanceOf(caller);
            perpVaultBalanceBefore = ERC20(USDC).balanceOf(address(cfg(perpId).vault));
            lockupPeriodBefore = lockupPeriod.lockupPeriod(cfg(perpId));
            timestampBefore = this.time();
            twAvgSqrtPriceBeforeX96 = perpManager.timeWeightedAvgSqrtPriceX96(perpId, TWAVG_WINDOW);
            utilFeePerSecBefore = perpManager.utilFeePerSecX96(perpId);
            insuranceBefore = perpManager.insurance(perpId);
            (longOIBefore, shortOIBefore) = perpManager.takerOpenInterest(perpId);
        }

        (uint256 amount0, uint256 amount1,, IMarginRatios.MarginRatios memory mrs, uint160 sqrtPriceBeforeX96) =
        openMakerPositionExpectReverts(
            caller, perpId, holder, margin, liquidity, tickLower, tickUpper, maxAmt0In, maxAmt1In
        );

        posId = perpManager.openMakerPos(
            perpId,
            IPerpManager.OpenMakerPositionParams({
                holder: holder,
                margin: margin,
                liquidity: liquidity,
                tickLower: tickLower,
                tickUpper: tickUpper,
                maxAmt0In: maxAmt0In,
                maxAmt1In: maxAmt1In
            })
        );
        if (posId != 0) {
            console2.log("Maker position opened");
            console2.log("Maker position ID:", posId);

            (uint160 sqrtPriceAfterX96,,,) = poolManager.getSlot0(perpId);
            assertEq(sqrtPriceAfterX96, sqrtPriceBeforeX96);

            assertEq(ERC20(USDC).balanceOf(caller).toInt256(), callerBalanceBefore.toInt256() - margin.toInt256());
            assertEq(ERC20(USDC).balanceOf(address(cfg(perpId).vault)), perpVaultBalanceBefore + margin);
            console2.log("ERC20(USDC).balanceOf(address(perpManager))", ERC20(USDC).balanceOf(address(perpManager)));
            console2.log("perpManagerBalanceBefore", perpManagerBalanceBefore);
            assertEq(ERC20(USDC).balanceOf(address(perpManager)), perpManagerBalanceBefore);
            console2.log("after checks");

            IPerpManager.Position memory position = pos(posId);

            assertEq(PoolId.unwrap(position.perpId), PoolId.unwrap(perpId));
            assertEq(position.margin, margin);
            console2.log("position.entryPerpDelta", position.entryPerpDelta);
            console2.log("amount0", amount0);
            console2.log("position.entryUsdDelta", position.entryUsdDelta);
            console2.log("amount1", amount1);
            assertEq(position.entryPerpDelta, -amount0.toInt256());
            assertEq(position.entryUsdDelta, -amount1.toInt256());
            assertEq(position.marginRatios.min, mrs.min);
            assertEq(position.marginRatios.max, mrs.max);
            assertEq(position.makerDetails.unlockTimestamp, timestampBefore + lockupPeriodBefore);
            assertEq(position.makerDetails.tickLower, tickLower);
            assertEq(position.makerDetails.tickUpper, tickUpper);
            assertEq(position.makerDetails.liquidity, liquidity);
            // internal vals
            // assertEq(position.entryCumlFundingX96, );
            // assertEq(position.entryCumlBadDebtX96, );
            // assertEq(position.entryCumlUtilizationX96, );
            // assertEq(position.makerDetails.entryCumlFundingBelowX96, );
            // assertEq(position.makerDetails.entryCumlFundingWithinX96, );
            // assertEq(position.makerDetails.entryCumlFundingDivSqrtPWithinX96, );

            // below may need to be changed if taker positions are open OR time passes
            uint256 twAvgSqrtPriceAfterX96 = perpManager.timeWeightedAvgSqrtPriceX96(perpId, TWAVG_WINDOW);
            assertEq(twAvgSqrtPriceAfterX96, twAvgSqrtPriceBeforeX96);
            uint256 twAvgMarkX96 = twAvgSqrtPriceAfterX96.fullMulDiv(twAvgSqrtPriceAfterX96, UINT_Q96);
            uint256 twAvgIndexX96 = ITimeWeightedAvg(cfg(perpId).beacon).timeWeightedAvg(TWAVG_WINDOW);
            int256 fundingPerSecondAfter = (twAvgMarkX96.toInt256() - twAvgIndexX96.toInt256()) / INTERVAL.toInt256();
            assertEq(perpManager.fundingPerSecondX96(perpId), fundingPerSecondAfter);
            assertEq(perpManager.utilFeePerSecX96(perpId), utilFeePerSecBefore);
            assertEq(perpManager.insurance(perpId), insuranceBefore);
            (uint128 longOAfter, uint128 shortOAfter) = perpManager.takerOpenInterest(perpId);
            assertEq(longOAfter, longOIBefore);
            assertEq(shortOAfter, shortOIBefore);
        }

        vm.stopPrank();
    }

    function openMakerPositionExpectReverts(
        address caller,
        PoolId perpId,
        address holder,
        uint128 margin,
        uint120 liquidity,
        int24 tickLower,
        int24 tickUpper,
        uint128 maxAmt0In,
        uint128 maxAmt1In
    )
        internal
        returns (
            uint256 amount0,
            uint256 amount1,
            uint256 mr,
            IMarginRatios.MarginRatios memory mrs,
            uint160 sqrtPriceX96
        )
    {
        uint128 liquidityGrossAfterLower;
        uint128 liquidityGrossAfterUpper;
        {
            (uint128 liquidityGrossBeforeLower,,,) = poolManager.getTickInfo(perpId, tickLower);
            liquidityGrossAfterLower = LiquidityMath.addDelta(liquidityGrossBeforeLower, liquidity.toInt128());

            (uint128 liquidityGrossBeforeUpper,,,) = poolManager.getTickInfo(perpId, tickUpper);
            liquidityGrossAfterUpper = LiquidityMath.addDelta(liquidityGrossBeforeUpper, liquidity.toInt128());
        }

        uint256 allowance = ERC20(USDC).allowance(caller, address(perpManager));
        uint256 balance = ERC20(USDC).balanceOf(caller);

        if (tickLower < tickUpper && tickLower > TickMath.MIN_TICK && tickUpper < TickMath.MAX_TICK && cfg(perpId).creator != address(0)) {
            int24 tick;
            (sqrtPriceX96, tick,,) = poolManager.getSlot0(perpId);

            BalanceDelta delta;
            int128 liquidityDelta = liquidity.toInt128();

            if (tick < tickLower) {
                // current tick is below the passed range; liquidity can only become in range by crossing from left to
                // right, when we'll need _more_ currency0 (it's becoming more valuable) so user must provide it
                delta = toBalanceDelta(
                    SqrtPriceMath.getAmount0Delta(
                        TickMath.getSqrtPriceAtTick(tickLower), TickMath.getSqrtPriceAtTick(tickUpper), liquidityDelta
                    ).toInt128(),
                    0
                );
            } else if (tick < tickUpper) {
                delta = toBalanceDelta(
                    SqrtPriceMath.getAmount0Delta(sqrtPriceX96, TickMath.getSqrtPriceAtTick(tickUpper), liquidityDelta)
                        .toInt128(),
                    SqrtPriceMath.getAmount1Delta(TickMath.getSqrtPriceAtTick(tickLower), sqrtPriceX96, liquidityDelta)
                        .toInt128()
                );
            } else {
                // current tick is above the passed range; liquidity can only become in range by crossing from right to
                // left, when we'll need _more_ currency1 (it's becoming more valuable) so user must provide it
                delta = toBalanceDelta(
                    0,
                    SqrtPriceMath.getAmount1Delta(
                        TickMath.getSqrtPriceAtTick(tickLower), TickMath.getSqrtPriceAtTick(tickUpper), liquidityDelta
                    ).toInt128()
                );
            }

            amount0 = delta.amount0().abs();
            amount1 = delta.amount1().abs();
            console2.log("amount0", amount0);
            console2.log("amount1", amount1);

            if (address(cfg(perpId).marginRatios) != address(0)) {
                uint256 priceX96 = sqrtPriceX96.fullMulDiv(sqrtPriceX96, UINT_Q96);
                uint256 notional = amount0.fullMulDiv(priceX96, UINT_Q96) + amount1;
                mr = margin.fullMulDiv(SCALE_1E6, notional + 1);
                mrs = IMarginRatios(marginRatios).marginRatios(cfg(perpId), true);
            }
        }

        if (cfg(perpId).creator == address(0)) {
            vm.expectRevert(IPerpManager.PerpDoesNotExist.selector);
            console2.log("Open maker position reverted: Perp does not exist");
        } else if (holder == address(0)) {
            vm.expectRevert(ERC721.TransferToZeroAddress.selector);
            console2.log("Open maker position reverted: Transfer to zero address");
            console2.log("Holder entered:", holder);
        } else if (liquidity == 0) {
            vm.expectRevert(IPerpManager.InvalidLiquidity.selector);
            console2.log("Open maker position reverted: Invalid liquidity");
            console2.log("Liquidity entered:", liquidity);
        } else if (tickLower >= tickUpper) {
            vm.expectRevert(abi.encodeWithSelector(Pool.TicksMisordered.selector, tickLower, tickUpper));
            console2.log("Open maker position reverted: Ticks misordered");
            console2.log("Tick lower entered:", tickLower);
            console2.log("Tick upper entered:", tickUpper);
        } else if (tickLower < TickMath.MIN_TICK) {
            vm.expectRevert(abi.encodeWithSelector(Pool.TickLowerOutOfBounds.selector, tickLower));
            console2.log("Open maker position reverted: Tick lower out of bounds");
            console2.log("Tick lower entered:", tickLower);
            console2.log("Min tick:", TickMath.MIN_TICK);
        } else if (tickUpper > TickMath.MAX_TICK) {
            vm.expectRevert(abi.encodeWithSelector(Pool.TickUpperOutOfBounds.selector, tickUpper));
            console2.log("Open maker position reverted: Tick upper out of bounds");
            console2.log("Tick upper entered:", tickUpper);
            console2.log("Max tick:", TickMath.MAX_TICK);
        } else if (liquidityGrossAfterLower > Pool.tickSpacingToMaxLiquidityPerTick(TICK_SPACING)) {
            vm.expectRevert(abi.encodeWithSelector(Pool.TickLiquidityOverflow.selector, tickLower));
            console2.log("Open maker position reverted: Tick liquidity overflow");
            console2.log("Tick lower entered:", tickLower);
            console2.log("Liquidity gross after lower:", liquidityGrossAfterLower);
            console2.log("Max liquidity per tick:", Pool.tickSpacingToMaxLiquidityPerTick(TICK_SPACING));
        } else if (liquidityGrossAfterUpper > Pool.tickSpacingToMaxLiquidityPerTick(TICK_SPACING)) {
            vm.expectRevert(abi.encodeWithSelector(Pool.TickLiquidityOverflow.selector, tickUpper));
            console2.log("Open maker position reverted: Tick liquidity overflow");
            console2.log("Tick upper entered:", tickUpper);
            console2.log("Liquidity gross after upper:", liquidityGrossAfterUpper);
            console2.log("Max liquidity per tick:", Pool.tickSpacingToMaxLiquidityPerTick(TICK_SPACING));
        } else if (tickLower % TICK_SPACING != 0) {
            vm.expectRevert(abi.encodeWithSelector(TickBitmap.TickMisaligned.selector, tickLower, TICK_SPACING));
            console2.log("Open maker position reverted: Tick lower misaligned");
            console2.log("Tick lower entered:", tickLower);
            console2.log("Tick spacing:", TICK_SPACING);
        } else if (tickUpper % TICK_SPACING != 0) {
            vm.expectRevert(abi.encodeWithSelector(TickBitmap.TickMisaligned.selector, tickUpper, TICK_SPACING));
            console2.log("Open maker position reverted: Tick upper misaligned");
            console2.log("Tick upper entered:", tickUpper);
            console2.log("Tick spacing:", TICK_SPACING);
        } else if (amount0 > type(int128).min.abs()) {
            vm.expectRevert(SafeCast.SafeCastOverflow.selector);
            console2.log("Open maker position reverted: Amount0 overflow");
            console2.log("Amount0:", amount0);
            console2.log("type(int128).min.abs()", type(int128).min.abs());
        } else if (amount1 > type(int128).min.abs()) {
            vm.expectRevert(SafeCast.SafeCastOverflow.selector);
            console2.log("Open maker position reverted: Amount1 overflow");
            console2.log("Amount1:", amount1);
            console2.log("type(int128).min.abs()", type(int128).min.abs());
        } else if (amount0 > maxAmt0In) {
            vm.expectRevert(abi.encodeWithSelector(UniV4Router.MaximumAmountExceeded.selector, maxAmt0In, amount0));
            console2.log("Open maker position reverted: Maximum amount exceeded");
            console2.log("Max amt0 in entered:", maxAmt0In);
            console2.log("Amount0:", amount0);
        } else if (amount1 > maxAmt1In) {
            vm.expectRevert(abi.encodeWithSelector(UniV4Router.MaximumAmountExceeded.selector, maxAmt1In, amount1));
            console2.log("Open maker position reverted: Maximum amount exceeded");
            console2.log("Max amt1 in entered:", maxAmt1In);
            console2.log("Amount1:", amount1);
        } else if (amount0 > ACCOUNTING_TOKEN_SUPPLY) {
            vm.expectRevert("panic: arithmetic underflow or overflow (0x11)");
            console2.log("Open maker position reverted: Amount0 overflow");
            console2.log("Amount0:", amount0);
            console2.log("Accounting token supply:", ACCOUNTING_TOKEN_SUPPLY);
        } else if (amount1 > ACCOUNTING_TOKEN_SUPPLY) {
            vm.expectRevert("panic: arithmetic underflow or overflow (0x11)");
            console2.log("Open maker position reverted: Amount1 overflow");
            console2.log("Amount1:", amount1);
            console2.log("Accounting token supply:", ACCOUNTING_TOKEN_SUPPLY);
        } else if (allowance < margin) {
            vm.expectRevert(SafeTransferLib.TransferFromFailed.selector);
            console2.log("Open maker position reverted: Insufficient allowance");
            console2.log("Margin entered:", margin);
            console2.log("Allowance:", allowance);
        } else if (balance < margin) {
            vm.expectRevert(SafeTransferLib.TransferFromFailed.selector);
            console2.log("Open maker position reverted: Insufficient balance");
            console2.log("Margin entered:", margin);
            console2.log("Balance:", balance);
        } else if (margin < MIN_OPENING_MARGIN) {
            vm.expectRevert(IPerpManager.InvalidMargin.selector);
            console2.log("Open maker position reverted: Invalid margin");
            console2.log("Margin entered:", margin);
            console2.log("Min opening margin:", MIN_OPENING_MARGIN);
        } else if (mr < mrs.min || mr > mrs.max) {
            vm.expectRevert(IPerpManager.InvalidMarginRatio.selector);
            console2.log("Open maker position reverted: Invalid margin ratio");
            console2.log("Margin ratio entered:", mr);
            console2.log("Min margin ratio:", mrs.min);
            console2.log("Max margin ratio:", mrs.max);
        }
    }

    function openTakerPosition(
        address caller,
        PoolId perpId,
        address holder,
        bool isLong,
        uint128 margin,
        uint24 marginRatio,
        uint128 unspecifiedAmountLimit
    ) internal returns (uint256 posId) {
        vm.startPrank(caller);

        uint256 perpManagerBalanceBefore;
        uint256 perpVaultBalanceBefore;
        uint256 creatorBalanceBefore;
        uint256 lockupPeriodBefore;
        uint256 timestampBefore;
        uint256 twAvgSqrtPriceBeforeX96;
        uint256 utilFeePerSecBefore;
        uint128 insuranceBefore;
        uint128 longOIBefore;
        uint128 shortOIBefore;
        if (cfg(perpId).creator != address(0)) {
            perpManagerBalanceBefore = ERC20(USDC).balanceOf(address(perpManager));
            perpVaultBalanceBefore = ERC20(USDC).balanceOf(address(cfg(perpId).vault));
            creatorBalanceBefore = ERC20(USDC).balanceOf(cfg(perpId).creator);
            lockupPeriodBefore = lockupPeriod.lockupPeriod(cfg(perpId));
            timestampBefore = this.time();
            twAvgSqrtPriceBeforeX96 = perpManager.timeWeightedAvgSqrtPriceX96(perpId, TWAVG_WINDOW);
            utilFeePerSecBefore = perpManager.utilFeePerSecX96(perpId);
            insuranceBefore = perpManager.insurance(perpId);
            (longOIBefore, shortOIBefore) = perpManager.takerOpenInterest(perpId);
        }

        (uint160 sqrtPriceBeforeX96,,,) = poolManager.getSlot0(perpId);
        uint128 liquidity = poolManager.getLiquidity(perpId);
        (uint256 notional, uint256 callerBalanceBefore, uint256 creatorFeeAmt, uint256 insuranceFeeAmt, uint256 lpFeeAmt, uint256 protocolFeeAmt, IMarginRatios.MarginRatios memory mrs) = openTakerPositionExpectReverts(caller, perpId, holder, isLong, margin, marginRatio, unspecifiedAmountLimit);

        posId = perpManager.openTakerPos(
            perpId,
            IPerpManager.OpenTakerPositionParams({
                holder: holder,
                isLong: isLong,
                margin: margin,
                marginRatio: marginRatio,
                unspecifiedAmountLimit: unspecifiedAmountLimit
            })
        );

        if (posId != 0) {
            console2.log("Taker position opened");
            console2.log("Taker position ID:", posId);

            (uint160 sqrtPriceAfterX96,,,) = poolManager.getSlot0(perpId);
 
            // TODO: add stronger asserts about price if possible
            if (isLong) {
                assertGt(sqrtPriceAfterX96, sqrtPriceBeforeX96);
            } else {
                assertLt(sqrtPriceAfterX96, sqrtPriceBeforeX96);
            }

            // console2.log("ERC20(USDC).balanceOf(caller)", ERC20(USDC).balanceOf(caller));
            // console2.log("callerBalanceBefore", callerBalanceBefore);
            // console2.log("margin entered", margin);
            // console2.log("position.margin", position.margin);
            // console2.log("creator", cfg(perpId).creator);
            // console2.log("caller", caller);
            uint256 expectedBalanceOfCaller = callerBalanceBefore - margin;
            if (cfg(perpId).creator == caller) {
                expectedBalanceOfCaller += creatorFeeAmt;
            }
            // console2.log("before assert");
            assertEq(ERC20(USDC).balanceOf(caller), expectedBalanceOfCaller);
            // console2.log("after assert");
            assertEq(ERC20(USDC).balanceOf(address(cfg(perpId).vault)), perpVaultBalanceBefore + margin - protocolFeeAmt - creatorFeeAmt);
            assertEq(ERC20(USDC).balanceOf(address(perpManager)), perpManagerBalanceBefore + protocolFeeAmt);
            uint256 expectedBalanceOfCreator = creatorBalanceBefore + creatorFeeAmt;
            if (cfg(perpId).creator == caller) {
                expectedBalanceOfCreator -= margin;
            }
            assertEq(ERC20(USDC).balanceOf(cfg(perpId).creator), expectedBalanceOfCreator);

            IPerpManager.Position memory position = pos(posId);

            assertEq(PoolId.unwrap(position.perpId), PoolId.unwrap(perpId));
            assertEq(position.margin, margin - creatorFeeAmt - insuranceFeeAmt - lpFeeAmt - protocolFeeAmt);
            int256 expectedAmt1Delta = isLong ? -notional.toInt256() : notional.toInt256();
            assertEq(position.entryUsdDelta, expectedAmt1Delta);
            // internal vals
            // assertEq(position.entryCumlFundingX96, );
            // assertEq(position.entryCumlBadDebtX96, );
            // assertEq(position.entryCumlUtilizationX96, );
            assertEq(position.marginRatios.min, mrs.min);
            assertEq(position.marginRatios.max, mrs.max);
            assertEq(position.makerDetails.unlockTimestamp, 0);
            assertEq(position.makerDetails.tickLower, 0);
            assertEq(position.makerDetails.tickUpper, 0);
            assertEq(position.makerDetails.liquidity, 0);
            assertEq(position.makerDetails.entryCumlFundingBelowX96, 0);
            assertEq(position.makerDetails.entryCumlFundingWithinX96, 0);
            assertEq(position.makerDetails.entryCumlFundingDivSqrtPWithinX96, 0);

            // // below may need to be changed if taker positions are open OR time passes
            uint256 twAvgSqrtPriceAfterX96 = perpManager.timeWeightedAvgSqrtPriceX96(perpId, TWAVG_WINDOW);
            if (isLong) {
                assertGt(twAvgSqrtPriceAfterX96, twAvgSqrtPriceBeforeX96);
            } else {
                assertLt(twAvgSqrtPriceAfterX96, twAvgSqrtPriceBeforeX96);
            }
            uint256 twAvgMarkX96 = twAvgSqrtPriceAfterX96.fullMulDiv(twAvgSqrtPriceAfterX96, UINT_Q96);
            uint256 twAvgIndexX96 = ITimeWeightedAvg(cfg(perpId).beacon).timeWeightedAvg(TWAVG_WINDOW);
            int256 fundingPerSecondAfter = (twAvgMarkX96.toInt256() - twAvgIndexX96.toInt256()) / INTERVAL.toInt256();
            assertEq(perpManager.fundingPerSecondX96(perpId), fundingPerSecondAfter);
            console2.log("before assert");
            console2.log("perpManager.utilFeePerSecX96(perpId)", perpManager.utilFeePerSecX96(perpId));
            console2.log("utilFeePerSecBefore", utilFeePerSecBefore);
            assertGe(perpManager.utilFeePerSecX96(perpId), utilFeePerSecBefore);
            console2.log("before assert");
            assertEq(perpManager.insurance(perpId), insuranceBefore + insuranceFeeAmt);
            (uint128 longOAfter, uint128 shortOAfter) = perpManager.takerOpenInterest(perpId);
            uint256 expectedLongO = isLong ? longOIBefore + position.entryPerpDelta.abs() : longOIBefore;
            assertEq(longOAfter, expectedLongO);
            uint256 expectedShortO = !isLong ? shortOIBefore + position.entryPerpDelta.abs() : shortOIBefore;
            assertEq(shortOAfter, expectedShortO);
        }

        vm.stopPrank();
    }

    function openTakerPositionExpectReverts(
        address caller,
        PoolId perpId,
        address holder,
        bool isLong,
        uint128 margin,
        uint24 marginRatio,
        uint128 unspecifiedAmountLimit
    ) internal returns (uint256 notional, uint256 callerBalance, uint256 creatorFeeAmt, uint256 insuranceFeeAmt, uint256 lpFeeAmt, uint256 protocolFeeAmt, IMarginRatios.MarginRatios memory mrs) {
        (bytes memory unexpectedReason, int256 perpDelta, int256 usdDelta) = perpManager.quoteOpenTakerPosition(perpId, IPerpManager.OpenTakerPositionParams({
            holder: holder,
            isLong: isLong,
            margin: margin,
            marginRatio: marginRatio,
            unspecifiedAmountLimit: unspecifiedAmountLimit
        }));
        console2.log("PAST QUOTE");
        uint256 unexpectedReasonLength = unexpectedReason.length;
        console2.logBytes(unexpectedReason);
        console2.log("unexpectedReason length", unexpectedReasonLength);
        console2.log("perpDelta", perpDelta);
        console2.log("usdDelta", usdDelta);

        if (marginRatio != 0) {
            notional = margin.fullMulDiv(SCALE_1E6, marginRatio);
        } else {
            notional = margin.fullMulDiv(SCALE_1E6, marginRatio + 1);
        }

        (uint24 creatorFee, uint24 insuranceFee, uint24 lpFee) = fees.fees(cfg(perpId));
        uint24 protocolFee = perpManager.protocolFee();
        creatorFeeAmt = notional.mulDiv(creatorFee, SCALE_1E6); // creatorFee * notional
        insuranceFeeAmt = notional.mulDiv(insuranceFee, SCALE_1E6); // insuranceFee * notional
        lpFeeAmt = notional.mulDiv(lpFee, SCALE_1E6); // lpFee * notional
        protocolFeeAmt = notional.mulDiv(protocolFee, SCALE_1E6); // protocolFee * notional
        uint256 totalFeeAmt = creatorFeeAmt + insuranceFeeAmt + lpFeeAmt + protocolFeeAmt;

        console2.log("lpFeeAmt              :", lpFeeAmt);
        console2.log("lpFeeAmt / 2          :", lpFeeAmt / 2);
        console2.log("type(int128).max.abs():", type(int128).max.abs());

        console2.log("margin.toIn256()", margin.toInt256());
        console2.log("totalFees.toIn256()", totalFeeAmt.toInt256());
        int256 adjustedMargin = margin.toInt256() - totalFeeAmt.toInt256();
        console2.log("adjustedMargin", adjustedMargin);
        console2.log("notional before fees calced", notional);
        if (marginRatio != 0 && adjustedMargin >= 0) {
            notional = adjustedMargin.toUint256().fullMulDiv(SCALE_1E6, marginRatio);
            console2.log("SIMULATED NOTIONAL after fees calced", notional);
            if (adjustedMargin != 0) marginRatio = adjustedMargin.toUint256().fullMulDiv(SCALE_1E6, notional + 1).toUint24();
        }

        console2.log("calced marginRatio %6e", marginRatio);

        mrs = IMarginRatios(marginRatios).marginRatios(cfg(perpId), false);

        uint256 allowance = ERC20(USDC).allowance(caller, address(perpManager));
        callerBalance = ERC20(USDC).balanceOf(caller);

        if (cfg(perpId).creator == address(0)) {
            vm.expectRevert(IPerpManager.PerpDoesNotExist.selector);
            console2.log("Open taker position reverted: Perp does not exist");
        } else if (holder == address(0)) {
            vm.expectRevert(ERC721.TransferToZeroAddress.selector);
            console2.log("Open taker position reverted: Transfer to zero address");
            console2.log("Holder entered:", holder);
        } else if (marginRatio == 0) {
            vm.expectRevert(FixedPointMathLib.FullMulDivFailed.selector);
            console2.log("Open taker position reverted: Full mul div failed");
            console2.log("Margin ratio entered:", marginRatio);
            console2.log("Notional:", notional);
        } else if (adjustedMargin < 0) {
            vm.expectRevert("panic: arithmetic underflow or overflow (0x11)");
            console2.log("Open taker position reverted: fees exceed margin");
            console2.log("Margin entered:", margin);
            console2.log("Total fees:", totalFeeAmt);
        } else if (poolManager.getLiquidity(perpId) == 0) {
            vm.expectRevert(Pool.NoLiquidityToReceiveFees.selector);
            console2.log("Open taker position reverted: Perp has no liquidity");
        } else if (notional == 0) {
            vm.expectRevert(IPoolManager.SwapAmountCannotBeZero.selector);
            console2.log("Open taker position reverted: Swap amount cannot be zero");
            console2.log("Margin entered:", margin);
            console2.log("marginRatio entered %6e", marginRatio);
            console2.log("Notional:", notional);
        } else if (Quoter.parseSelector(unexpectedReason) == UniV4Router.MinimumAmountInsufficient.selector) {
            vm.expectRevert(UniV4Router.MinimumAmountInsufficient.selector);
            console2.log("Open taker position reverted: Minimum amount insufficient");
        } else if (Quoter.parseSelector(unexpectedReason) == UniV4Router.MaximumAmountExceeded.selector) {
            vm.expectRevert(UniV4Router.MaximumAmountExceeded.selector);
            console2.log("Open taker position reverted: Maximum amount exceeded");
        } else if (Quoter.parseSelector(unexpectedReason) == IPerpManager.ZeroDelta.selector) {
            vm.expectRevert(IPerpManager.ZeroDelta.selector);
            console2.log("Open taker position reverted: Zero delta");
        } else if (Quoter.parseSelector(unexpectedReason) == IPerpManager.CouldNotFullyFill.selector) {
            vm.expectRevert(IPerpManager.CouldNotFullyFill.selector);
            console2.log("Open taker position reverted: Could Not Fully Fill");
        } else if (lpFeeAmt / 2 > type(uint120).max) {
            vm.expectRevert("panic: arithmetic underflow or overflow (0x11)");
            console2.log("Open taker position reverted: LP fee amount overflow");
            console2.log("LP fee amount / 2:", lpFeeAmt / 2);
            console2.log("type(uint120).max:", type(uint120).max);
        } else if (notional + 1 > ACCOUNTING_TOKEN_SUPPLY) {
            vm.expectRevert("panic: arithmetic underflow or overflow (0x11)");
            console2.log("Open taker position reverted: Notional overflow");
            console2.log("Notional + 1:", notional + 1);
            console2.log("Accounting token supply:", ACCOUNTING_TOKEN_SUPPLY);
        } else if (allowance < margin) {
            vm.expectRevert(SafeTransferLib.TransferFromFailed.selector);
            console2.log("Open maker position reverted: Insufficient allowance");
            console2.log("Margin entered:", margin);
            console2.log("Allowance:", allowance);
        } else if (callerBalance < margin) {
            vm.expectRevert(SafeTransferLib.TransferFromFailed.selector);
            console2.log("Open maker position reverted: Insufficient balance");
            console2.log("Margin entered:", margin);
            console2.log("Balance:", callerBalance);
        } else if (adjustedMargin < MIN_OPENING_MARGIN.toInt256()) {
            vm.expectRevert(IPerpManager.InvalidMargin.selector);
            console2.log("Open taker position reverted: Invalid margin");
            console2.log("Margin entered:", margin);
            console2.log("Min opening margin:", MIN_OPENING_MARGIN);
        } else if (marginRatio < mrs.min || marginRatio > mrs.max) {
            vm.expectRevert(IPerpManager.InvalidMarginRatio.selector);
            console2.log("Open taker position reverted: Invalid margin ratio");
            console2.log("Margin ratio entered:", marginRatio);
            console2.log("Min margin ratio:", mrs.min);
            console2.log("Max margin ratio:", mrs.max);
        }
    }

    function adjustMargin() internal {
        // TODO
    }

    function adjustNotional() internal {
        // TODO
    }

    function closePosition() internal {
        // TODO
    }

    function transferPosition() internal {
        // TODO
    }

    /* UTILITY FUNCTIONS */

    // this is a workaround via ir caching block.timestamp
    function time() external view returns (uint256) {
        return block.timestamp;
    }

    function x96toE6(uint256 x96) internal pure returns (uint256) {
        return FixedPointMathLib.fullMulDiv(x96, SCALE_1E6, UINT_Q96);
    }

    function x96toE6(int256 x96) internal pure returns (int256) {
        return SignedMath.fullMulDivSigned(x96, SCALE_1E6.toInt256(), UINT_Q96);
    }

    function sqrtPriceX96ToPriceX96(uint160 sqrtPriceX96) internal pure returns (uint256) {
        return FixedPointMathLib.fullMulDiv(sqrtPriceX96, sqrtPriceX96, UINT_Q96);
    }

    function cfg(PoolId perpId) internal view returns (IPerpManager.PerpConfig memory perpConfig) {
        (
            perpConfig.key,
            perpConfig.creator,
            perpConfig.vault,
            perpConfig.beacon,
            perpConfig.fees,
            perpConfig.marginRatios,
            perpConfig.lockupPeriod,
            perpConfig.sqrtPriceImpactLimit
        ) = perpManager.cfgs(perpId);
    }

    function pos(uint256 posId) internal view returns (IPerpManager.Position memory position) {
        (
            position.perpId,
            position.margin,
            position.entryPerpDelta,
            position.entryUsdDelta,
            position.entryCumlFundingX96,
            position.entryCumlBadDebtX96,
            position.entryCumlUtilizationX96,
            position.marginRatios,
            position.makerDetails
        ) = perpManager.positions(posId);
    }

    function printMarkAndIndex(PoolId perpId) internal view {
        (uint160 sqrtPriceX96,,,) = StateLibrary.getSlot0(poolManager, perpId);
        uint256 priceX96 = FixedPointMathLib.fullMulDiv(sqrtPriceX96, sqrtPriceX96, UINT_Q96);
        console2.log("Price: %6e", x96toE6(priceX96));

        uint256 indexPriceX96 = IBeacon(cfg(perpId).beacon).data();
        console2.log("Index Price: %6e", x96toE6(indexPriceX96));
    }

    function printMakerPosition(uint256 posId, IPerpManager.Position memory position) internal view {
        printTakerPosition(posId, position);
        IPerpManager.MakerDetails memory makerDetails = position.makerDetails;
        console2.log("Unlock Timestamp:", makerDetails.unlockTimestamp);
        console2.log("Tick Lower:", makerDetails.tickLower);
        console2.log("Tick Upper:", makerDetails.tickUpper);
        console2.log("Liquidity:", makerDetails.liquidity);
        console2.log("Entry Cuml Funding Below: %6e", x96toE6(makerDetails.entryCumlFundingBelowX96));
        console2.log("Entry Cuml Funding Within: %6e", x96toE6(makerDetails.entryCumlFundingWithinX96));
        console2.log("Entry Cuml Funding / SqrtP Within: %6e", x96toE6(makerDetails.entryCumlFundingDivSqrtPWithinX96));
    }

    function printTakerPosition(uint256 posId, IPerpManager.Position memory position) internal view {
        console2.log("Holder:", ERC721(perpManager).ownerOf(posId));
        console2.log("Margin: %6e", position.margin);
        console2.log("Entry Perp Delta: %6e", position.entryPerpDelta);
        console2.log("Entry Usd Delta: %6e", position.entryUsdDelta);
        console2.log("Entry Cuml Funding: %6e", x96toE6(position.entryCumlFundingX96));
        console2.log("Entry Cuml Bad Debt: %6e", x96toE6(position.entryCumlBadDebtX96));
        console2.log("Min Margin Ratio: %6e", position.marginRatios.min);
        console2.log("Max Margin Ratio: %6e", position.marginRatios.max);
        console2.log("Liquidation Margin Ratio: %6e", position.marginRatios.liq);
    }

    function sqrtPriceLimitX96(
        PoolId perpId,
        bool zeroForOne
    ) internal returns (uint160 limit) {
        IPerpManager.PerpConfig memory perpConfig = cfg(perpId);
        // get the time-weighted average sqrt price of the perp
        uint256 twAvgSqrtPX96 = perpManager.timeWeightedAvgSqrtPriceX96(perpId, TWAVG_WINDOW);
        // the sqrt factor used on twAvgSqrtPX96 to get a sqrt price limit is based on swap direction
        // e.g. on a long, 10% higher than current twAvgPrice would have a multiplier of sqrt(1.1) * 2^96
        uint256 multiplierX96 = perpConfig.sqrtPriceImpactLimit.sqrtPriceImpactLimit(perpConfig, zeroForOne);

        // sqrtPriceLimit = twAvgSqrtPrice * multiplier; e.g. when price is 100$ and there is a 10% allowed upward
        // movement, sqrtPriceLimit = sqrt(1.1) * sqrt(100) = sqrt(110)
        limit = twAvgSqrtPX96.fullMulDiv(multiplierX96, UINT_Q96).toUint160();

        // if the computed sqrt price limit lies outside the min or max bounds of a Uniswap pool, restrict it
        // if this is used for a quote, we override the limit to allow a full swap
        if (limit > TickMath.MAX_SQRT_PRICE) limit = TickMath.MAX_SQRT_PRICE - 1;
        if (limit < TickMath.MIN_SQRT_PRICE) limit = TickMath.MIN_SQRT_PRICE + 1;
    }
}
