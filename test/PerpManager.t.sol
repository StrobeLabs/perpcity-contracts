// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {PerpManager} from "../src/PerpManager.sol";

import {BeaconRegistry} from "../src/beacons/BeaconRegistry.sol";
import {OwnableBeacon} from "../src/beacons/ownable/OwnableBeacon.sol";
import {IPerpManager} from "../src/interfaces/IPerpManager.sol";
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
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickBitmap} from "@uniswap/v4-core/src/libraries/TickBitmap.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId, PoolKey} from "@uniswap/v4-core/src/types/PoolId.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {console2} from "forge-std/console2.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {SafeTransferLib} from "solady/utils/SafeTransferLib.sol";
import {SafeCast} from "@uniswap/v4-core/src/libraries/SafeCast.sol";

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
            bound(startingSqrtPriceX96, TickMath.MIN_SQRT_PRICE - 1, TickMath.MAX_SQRT_PRICE + 1).toUint160();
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
        uint256 margin,
        uint120 liquidity,
        int24 tickLower,
        int24 tickUpper,
        uint128 maxAmt0In,
        uint128 maxAmt1In,
        uint256 balance,
        uint256 allowance
    ) public {
        console2.log();
        startingSqrtPriceX96 =
            bound(startingSqrtPriceX96, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE).toUint160();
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

        vm.deal(openMakerPosCaller, balance);
        vm.prank(openMakerPosCaller);
        ERC20(USDC).approve(address(perpManager), allowance);
        openMakerPosition(
            openMakerPosCaller, perpId, holder, margin, liquidity, tickLower, tickUpper, maxAmt0In, maxAmt1In
        );
    }

    function testFuzz_OpenMakerPosition_CorrectPer(
        address createPerpCaller,
        uint160 startingSqrtPriceX96,
        address openMakerPosCaller,
        address holder,
        uint256 margin,
        uint120 liquidity,
        int24 tickLower,
        int24 tickUpper,
        uint128 maxAmt0In,
        uint128 maxAmt1In,
        uint256 balance,
        uint256 allowance
    ) public {
        console2.log();
        startingSqrtPriceX96 =
            bound(startingSqrtPriceX96, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE).toUint160();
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

        vm.deal(openMakerPosCaller, balance);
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
        uint256 margin,
        uint120 liquidity,
        int24 tickLower,
        int24 tickUpper,
        uint128 maxAmt0In,
        uint128 maxAmt1In
    ) public {
        console2.log();

        startingSqrtPriceX96 =
            bound(startingSqrtPriceX96, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE).toUint160();

        margin = bound(margin, MIN_OPENING_MARGIN - 1, type(uint256).max);
        uint256 balance = margin;
        uint256 allowance = margin;

        tickLower = bound(tickLower, TickMath.minUsableTick(TICK_SPACING), TickMath.maxUsableTick(TICK_SPACING) - TICK_SPACING).toInt24();
        tickLower = (tickLower / TICK_SPACING) * TICK_SPACING;
        tickUpper = bound(tickUpper, tickLower + TICK_SPACING, TickMath.maxUsableTick(TICK_SPACING)).toInt24();
        tickUpper = (tickUpper / TICK_SPACING) * TICK_SPACING;
        
        (uint256 amount0, uint256 amount1) = LiquidityAmounts.getAmountsForLiquidity(
            startingSqrtPriceX96,
            TickMath.getSqrtPriceAtTick(tickLower),
            TickMath.getSqrtPriceAtTick(tickUpper),
            liquidity
        );
        if (amount0 > type(uint128).max) amount0 = type(uint128).max;
        if (amount1 > type(uint128).max) amount1 = type(uint128).max;
        maxAmt0In = bound(maxAmt0In, amount0, type(uint128).max).toUint128();
        maxAmt1In = bound(maxAmt1In, amount1, type(uint128).max).toUint128();

        console2.log();

        // console2.log("createPerpCaller:", createPerpCaller);
        // console2.log("startingSqrtPriceX96:", startingSqrtPriceX96);
        // console2.log("openMakerPosCaller:", openMakerPosCaller);
        // console2.log("holder:", holder);
        // console2.log("margin:", margin);
        // console2.log("liquidity:", liquidity);
        // console2.log("tickLower:", tickLower);
        // console2.log("tickUpper:", tickUpper);
        // console2.log("maxAmt0In:", maxAmt0In);
        // console2.log("maxAmt1In:", maxAmt1In);
        // console2.log("amount0:", amount0);
        // console2.log("amount1:", amount1);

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

        vm.deal(openMakerPosCaller, balance);
        vm.prank(openMakerPosCaller);
        ERC20(USDC).approve(address(perpManager), allowance);
        openMakerPosition(
            openMakerPosCaller, perpId, holder, margin, liquidity, tickLower, tickUpper, maxAmt0In, maxAmt1In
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
        uint256 perpManagerBalanceBefore = USDC.balanceOf(address(perpManager));

        vm.startPrank(caller);

        createPerpExpectReverts(caller, beaconAddr, feesAddr, marginRatiosAddr, lockupPeriodAddr, sqrtPriceImpactLimitAddr, startingSqrtPriceX96);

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
            (uint160 sqrtPriceX96, int24 tick, uint24 protocolFee, uint24 lpFee) = poolManager.getSlot0(perpId);
            IPerpManager.PerpConfig memory perpConfig = cfg(perpId);

            assertEq(sqrtPriceX96, startingSqrtPriceX96);
            assertEq(tick, TickMath.getTickAtSqrtPrice(startingSqrtPriceX96));
            assertEq(protocolFee, 0);
            assertEq(lpFee, 0);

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

            assertEq(USDC.balanceOf(address(perpManager)), perpManagerBalanceBefore);
            assertEq(USDC.balanceOf(address(perpConfig.vault)), 0);

            address currency0 = address(Currency.unwrap(perpConfig.key.currency0));
            address currency1 = address(Currency.unwrap(perpConfig.key.currency1));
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
        bool sqrtPriceImpactLimitRegistered = perpManager.isSqrtPriceImpactLimitRegistered(ISqrtPriceImpactLimit(sqrtPriceImpactLimitAddr));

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
        } else if (startingSqrtPriceX96 < TickMath.MIN_SQRT_PRICE || startingSqrtPriceX96 >= TickMath.MAX_SQRT_PRICE) {
            vm.expectRevert(abi.encodeWithSelector(TickMath.InvalidSqrtPrice.selector, startingSqrtPriceX96));
            console2.log("Perp creation reverted: Invalid sqrt price");
            console2.log("Starting sqrt price entered:", startingSqrtPriceX96);
            console2.log("Min sqrt price:", TickMath.MIN_SQRT_PRICE);
            console2.log("Max sqrt price:", TickMath.MAX_SQRT_PRICE);
        }
    }

    function updateBeacon() internal {}

    function openMakerPosition(
        address caller,
        PoolId perpId,
        address holder,
        uint256 margin,
        uint120 liquidity,
        int24 tickLower,
        int24 tickUpper,
        uint128 maxAmt0In,
        uint128 maxAmt1In
    ) internal returns (uint256 posId) {
        vm.startPrank(caller);

        openMakerPositionExpectReverts(caller, perpId, holder, margin, liquidity, tickLower, tickUpper, maxAmt0In, maxAmt1In);

        // posId = 
        perpManager.openMakerPos(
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
        }

        vm.stopPrank();
    }

    function openMakerPositionExpectReverts(
        address caller,
        PoolId perpId,
        address holder,
        uint256 margin,
        uint120 liquidity,
        int24 tickLower,
        int24 tickUpper,
        uint128 maxAmt0In,
        uint128 maxAmt1In
    ) internal {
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

        uint256 amount0;
        uint256 amount1;
        if (tickLower < tickUpper && tickLower > TickMath.MIN_TICK && tickUpper < TickMath.MAX_TICK) {
            (uint160 sqrtPriceX96,int24 tick,,) = poolManager.getSlot0(perpId);

            (amount0, amount1) = LiquidityAmounts.getAmountsForLiquidity(
                sqrtPriceX96, TickMath.getSqrtPriceAtTick(tickLower), TickMath.getSqrtPriceAtTick(tickUpper), liquidity
            );
            // uniswap charges 1 extra
            if (tickLower > tick) {
                // range is above current tick
                amount0 += 1;
            } else if (tickUpper < tick) {
                // range is below current tick
                amount1 += 1;
            } else {
                // current tick is within range
                amount0 += 1;
                amount1 += 1;
            }
        }

        if (cfg(perpId).creator == address(0)) {
            vm.expectRevert(IPerpManager.PerpDoesNotExist.selector);
            console2.log("Open maker position reverted: Perp does not exist");
        } else if (holder == address(0)) {
            vm.expectRevert(abi.encodeWithSelector(ERC721.TransferToZeroAddress.selector));
            console2.log("Open maker position reverted: Transfer to zero address");
            console2.log("Holder entered:", holder);
        } else if (liquidity == 0) {
            vm.expectRevert(abi.encodeWithSelector(IPerpManager.InvalidLiquidity.selector, liquidity));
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
            vm.expectRevert(abi.encodeWithSelector(SafeCast.SafeCastOverflow.selector));
            console2.log("Open maker position reverted: Amount0 overflow");
            console2.log("Amount0:", amount0);
            console2.log("type(int128).min.abs()", type(int128).min.abs());
        } else if (amount1 > type(int128).min.abs()) {
            vm.expectRevert(abi.encodeWithSelector(SafeCast.SafeCastOverflow.selector));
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
            vm.expectRevert(abi.encodeWithSelector(IPerpManager.InvalidMargin.selector, margin));
            console2.log("Open maker position reverted: Invalid margin");
            console2.log("Margin entered:", margin);
            console2.log("Min opening margin:", MIN_OPENING_MARGIN);
        }
    }

    /* UTILITY FUNCTIONS */

    // this is a workaround via ir caching block.timestamp
    function time() external view returns (uint256) {
        return block.timestamp;
    }

    function x96toE6(uint256 x96) internal pure returns (uint256) {
        return FixedPointMathLib.mulDiv(x96, SCALE_1E6, UINT_Q96);
    }

    function x96toE6(int256 x96) internal pure returns (int256) {
        return SignedMath.fullMulDivSigned(x96, SCALE_1E6.toInt256(), UINT_Q96);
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
        (uint160 sqrtPriceX96,,,) = StateLibrary.getSlot0(POOL_MANAGER, perpId);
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

    // function openTakerPosition(uint24 marginRatio, uint256 notional, bool isLong)
    //     internal
    //     returns (uint256 takerPosId, IPerpManager.Position memory takerPos)
    // {
    //     IPerpManager.PerpConfig memory perpConfig = perpManager.cfgs(perpId);
    //     IMarginRatios.MarginRatios memory marginRatios = IMarginRatios(marginRatios).marginRatios(perpConfig, false);
    //     console2.log("minMarginRatio: %6e", marginRatios.min);
    //     console2.log("maxMarginRatio: %6e", marginRatios.max);
    //     console2.log("liqMarginRatio: %6e", marginRatios.liq);
    //     // add 2% to minMarginRatio to account for fees increasing opening leverage
    //     marginRatio = bound(marginRatio, marginRatios.min + TEN_PERCENT, marginRatios.max - TEN_PERCENT).toUint24();
    //     console2.log("Taker Margin Ratio: %6e", marginRatio);

    //     uint256 levX96 = FixedPointMathLib.fullMulDiv(UINT_Q96, SCALE_1E6, marginRatio);
    //     console2.log("levX96: %6e", x96toE6(levX96));

    //     // TODO: use a simulate function to get max and mins to use so that we don't hit price limits
    //     notional = bound(notional, MIN_NOTIONAL_TAKER_VALUE, MAX_NOTIONAL_TAKER_VALUE);
    //     console2.log("Taker Notional: %6e", notional);

    //     uint128 margin = FixedPointMathLib.fullMulDiv(notional, marginRatio, SCALE_1E6).toUint128();
    //     console2.log("Taker Margin: %6e", margin);

    //     IPerpManager.OpenTakerPositionParams memory takerParams = IPerpManager.OpenTakerPositionParams({
    //         holder: TAKER1,
    //         isLong: isLong,
    //         margin: margin,
    //         levX96: levX96,
    //         unspecifiedAmountLimit: isLong ? 0 : type(uint128).max
    //     });

    //     deal(USDC, TAKER1, margin);

    //     vm.startPrank(TAKER1);

    //     SafeTransferLib.safeApprove(USDC, address(perpManager), margin);
    //     takerPosId = perpManager.openTakerPos(perpId, takerParams);

    //     vm.stopPrank();

    //     assertGt(takerPosId, 0);

    //     takerPos = position(takerPosId);

    //     assertEq(ERC721(perpManager).ownerOf(takerPosId), TAKER1);

    //     assertGe(takerPos.margin, MIN_OPENING_MARGIN);
    //     assertLe(takerPos.margin, MAX_OPENING_MARGIN);
    //     assertLe(takerPos.margin, margin); // TODO: more specific check calculating fees

    //     if (isLong) assertGt(takerPos.entryPerpDelta, 0);
    //     else assertLt(takerPos.entryPerpDelta, 0);
    //     // TODO: more specific check calculating fees
    //     assertLe(takerPos.entryUsdDelta.abs(), notional);

    //     // TODO: change to check these are the same as before opening
    //     assertEq(takerPos.entryCumlFundingX96, 0);
    //     assertEq(takerPos.entryCumlBadDebtX96, 0);

    //     assertEq(takerPos.marginRatios.liq, marginRatios.liq);

    //     assertEq(takerPos.makerDetails.unlockTimestamp, 0);
    //     assertEq(takerPos.makerDetails.tickLower, 0);
    //     assertEq(takerPos.makerDetails.tickUpper, 0);
    //     assertEq(takerPos.makerDetails.liquidity, 0);
    //     assertEq(takerPos.makerDetails.entryCumlFundingBelowX96, 0);
    //     assertEq(takerPos.makerDetails.entryCumlFundingWithinX96, 0);
    //     assertEq(takerPos.makerDetails.entryCumlFundingDivSqrtPWithinX96, 0);

    //     console2.log("Taker Position ", takerPosId);
    //     printTakerPosition(takerPosId, takerPos);
    //     console2.log();
    // }

    // function adjustNotional(uint256 posId, int256 perpDelta) internal {
    //     address holder = ERC721(perpManager).ownerOf(posId);

    //     perpDelta = bound(perpDelta, -0.01e6, 0.01e6);
    //     console2.log("bound perpDelta: %6e", perpDelta);

    //     vm.startPrank(holder);

    //     if (perpDelta == 0) vm.expectRevert(IPerpManager.ZeroDelta.selector);

    //     perpManager.adjustNotional(
    //         IPerpManager.AdjustNotionalParams({
    //             posId: posId,
    //             perpDelta: perpDelta,
    //             usdLimit: perpDelta > 0 ? type(uint128).max : 0
    //         })
    //     );

    //     // TODO: add asserts

    //     vm.stopPrank();
    // }

    // function adjustMargin(uint256 posId, uint256 marginRatio) internal {
    //     IPerpManager.Position memory pos = position(posId);
    //     bool isMaker = pos.makerDetails.liquidity > 0;

    //     marginRatio = bound(
    //         marginRatio, pos.marginRatios.min + ZERO_POINT_ONE_PERCENT, pos.marginRatios.max - ZERO_POINT_ONE_PERCENT
    //     );

    //     IPerpManager.PerpConfig memory perpConfig = perpManager.cfgs(perpId);
    //     (uint160 sqrtPriceX96,,,) = StateLibrary.getSlot0(POOL_MANAGER, perpConfig.key.toId());
    //     uint256 priceX96 = sqrtPriceX96.fullMulDiv(sqrtPriceX96, UINT_Q96);

    //     uint256 notional = pos.entryPerpDelta.abs().fullMulDiv(priceX96, UINT_Q96);
    //     if (isMaker) notional += pos.entryUsdDelta.abs();

    //     uint256 newMargin = notional.fullMulDiv(marginRatio, SCALE_1E6);
    //     int256 marginDelta = newMargin.toInt256() - pos.margin.toInt256();

    //     address holder = ERC721(perpManager).ownerOf(posId);
    //     vm.startPrank(holder);

    //     if (marginDelta > 0) {
    //         deal(USDC, holder, marginDelta.abs());
    //         SafeTransferLib.safeApprove(USDC, address(perpManager), marginDelta.abs());
    //     }

    //     if (marginDelta == 0) vm.expectRevert(IPerpManager.InvalidMargin.selector);
    //     if (newMargin < MIN_OPENING_MARGIN) vm.expectRevert(IPerpManager.InvalidMargin.selector);

    //     perpManager.adjustMargin(IPerpManager.AdjustMarginParams({posId: posId, marginDelta: marginDelta}));

    //     // TODO: add asserts

    //     vm.stopPrank();
    // }

    // function closePosition(uint256 posId) internal {
    //     vm.startPrank(ERC721(perpManager).ownerOf(posId));

    //     perpManager.closePosition(
    //         IPerpManager.ClosePositionParams({posId: posId, minAmt0Out: 0, minAmt1Out: 0, maxAmt1In: type(uint128).max})
    //     );

    //     // TODO: add asserts

    //     vm.stopPrank();
    // }
}
