// // SPDX-License-Identifier: GPL-3.0-or-later
// pragma solidity ^0.8.26;

// import "forge-std/Test.sol";
// import { console2 } from "forge-std/console2.sol";
// import { Hooks } from "@uniswap/v4-core/src/libraries/Hooks.sol";
// import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
// import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
// import { BalanceDelta } from "@uniswap/v4-core/src/types/BalanceDelta.sol";
// import { PoolId } from "@uniswap/v4-core/src/types/PoolId.sol";
// import { LiquidityAmounts } from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
// import { TestnetUSDC } from "../src/testnet/TestnetUSDC.sol";
// import { TestnetBeacon } from "../src/testnet/TestnetBeacon.sol";
// import { PerpHook } from "../src/PerpHook.sol";
// import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
// import { IPositionManager } from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
// import { EasyPosm } from "./utils/EasyPosm.sol";
// import { Fixtures } from "./utils/Fixtures.sol";
// import { FixedPoint96 } from "@uniswap/v4-core/src/libraries/FixedPoint96.sol";
// import { SafeCast } from "@uniswap/v4-core/src/libraries/SafeCast.sol";
// import { UniversalRouter } from "@uniswap/universal-router/contracts/UniversalRouter.sol";
// import { RouterParameters } from "@uniswap/universal-router/contracts/types/RouterParameters.sol";
// import { Positions } from "../src/libraries/Positions.sol";
// import { Perp } from "../src/libraries/Perp.sol";
// import { FullMath } from "@uniswap/v4-core/src/libraries/FullMath.sol";
// import { TokenMath } from "../src/libraries/TokenMath.sol";
// import { ExternalContracts } from "../src/libraries/ExternalContracts.sol";
// import { IPermit2 } from "@uniswap/permit2/src/interfaces/IPermit2.sol";
// import { Params } from "../src/libraries/Params.sol";
// import { ITWAPBeacon } from "../src/interfaces/ITWAPBeacon.sol";
// import { Bounds } from "../src/libraries/Bounds.sol";
// import { Fees } from "../src/libraries/Fees.sol";

// contract PerpTest is Test, Fixtures {
//     using EasyPosm for IPositionManager;
//     using StateLibrary for IPoolManager;
//     using SafeCast for *;
//     using TokenMath for uint128;

//     UniversalRouter router;
//     TestnetUSDC usdc;
//     TestnetBeacon beacon;
//     PerpHook perpHook;
//     PoolId poolId;

//     uint160 constant SQRT_5_X96 = 177_159_557_114_295_718_903_631_839_232; // 2 ** 96 * sqrt(5)
//     uint160 constant SQRT_50_X96 = 560_227_709_747_861_419_891_227_623_424; // 2 ** 96 * sqrt(50)
//     uint160 constant SQRT_95_X96 = 772_220_606_343_637_126_322_442_993_664; // 2 ** 96 * sqrt(95)

//     uint256 constant NUMBER_45_X96 = 45 * FixedPoint96.Q96;
//     uint256 constant NUMBER_50_X96 = 50 * FixedPoint96.Q96;
//     uint256 constant NUMBER_55_X96 = 55 * FixedPoint96.Q96;

//     uint24 constant TRADING_FEE = 5000; // 0.5%
//     uint128 immutable TRADING_FEE_CREATOR_SPLIT_X96 = (1 * FixedPoint96.Q96 / 100).toUint128(); // 1%
//     uint128 immutable TRADING_FEE_INSURANCE_SPLIT_X96 = (10 * FixedPoint96.Q96 / 100).toUint128(); // 10%
//     Bounds.MarginBounds MARGIN_BOUNDS = Bounds.MarginBounds({
//         minOpeningMargin: 0,
//         maxOpeningMargin: 1000e6 // 1000 USDC
//      });
//     Bounds.LeverageBounds LEVERAGE_BOUNDS = Bounds.LeverageBounds({
//         minOpeningLeverageX96: 0,
//         maxOpeningLeverageX96: (10 * FixedPoint96.Q96).toUint128(),
//         liquidationLeverageX96: (10 * FixedPoint96.Q96).toUint128()
//     });
//     uint128 immutable LIQUIDATION_FEE_X96 = (1 * FixedPoint96.Q96 / 100).toUint128(); // 1%
//     uint128 immutable LIQUIDATION_FEE_SPLIT_X96 = (50 * FixedPoint96.Q96 / 100).toUint128(); // 50%
//     int128 constant FUNDING_INTERVAL = 1 days;
//     int24 constant TICK_SPACING = 30;
//     uint160 constant STARTING_SQRT_PRICE_X96 = SQRT_50_X96;
//     uint32 constant INITIAL_CARDINALITY_NEXT = 100;
//     uint32 constant TWAP_WINDOW = 1 hours;
//     uint256 constant PRICE_IMPACT_BAND_X96 = 5 * FixedPoint96.Q96 / 100; // 5%
//     uint256 constant MAKER_LOCKUP_PERIOD = 1 hours;
//     uint256 constant MARKET_DEATH_THRESHOLD_X96 = 95 * FixedPoint96.Q96 / 100; // 95%

//     address creationFeeRecipient = vm.addr(1);
//     address perpCreator = vm.addr(2);
//     address beaconOwner = vm.addr(3);
//     address maker1 = vm.addr(4);
//     address taker1 = vm.addr(5);
//     address taker2 = vm.addr(6);

//     function setUp() public {
//         // creates the pool manager, utility routers
//         deployFreshManagerAndRouters();

//         deployPosm(manager);

//         RouterParameters memory params = RouterParameters({
//             permit2: address(permit2),
//             weth9: address(0),
//             v2Factory: address(0),
//             v3Factory: address(0),
//             pairInitCodeHash: bytes32(0),
//             poolInitCodeHash: bytes32(0),
//             v4PoolManager: address(manager),
//             v3NFTPositionManager: address(0),
//             v4PositionManager: address(posm)
//         });
//         router = new UniversalRouter(params);

//         usdc = new TestnetUSDC();

//         ExternalContracts.Contracts memory externalContracts = ExternalContracts.Contracts({
//             poolManager: manager,
//             router: router,
//             positionManager: posm,
//             permit2: IPermit2(address(permit2)),
//             usdc: usdc,
//             creationFeeRecipient: creationFeeRecipient
//         });

//         beacon = new TestnetBeacon(beaconOwner, NUMBER_50_X96, INITIAL_CARDINALITY_NEXT);

//         vm.prank(beaconOwner);
//         beacon.updateData(bytes(""), bytes(abi.encode(NUMBER_50_X96)));
//         vm.stopPrank();

//         // Deploy the hook to an address with the correct flag
//         address flags = address(
//             uint160(
//                 Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.AFTER_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG
//                     | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
//                     | Hooks.BEFORE_DONATE_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG
//             ) ^ (0x4444 << 144) // Namespace the hook to avoid collisions
//         );
//         // Add all the necessary constructor arguments from the hook
//         bytes memory constructorArgs = abi.encode(externalContracts, 1_000_000); // 1 USDC creation fee
//         deployCodeTo("PerpHook.sol:PerpHook", constructorArgs, flags);
//         perpHook = PerpHook(flags);

//         Params.CreatePerpParams memory createPerpParams = Params.CreatePerpParams({
//             beacon: address(beacon),
//             fees: Fees.FeeInfo({
//                 tradingFee: TRADING_FEE,
//                 tradingFeeCreatorSplitX96: TRADING_FEE_CREATOR_SPLIT_X96,
//                 tradingFeeInsuranceSplitX96: TRADING_FEE_INSURANCE_SPLIT_X96,
//                 liquidationFeeX96: LIQUIDATION_FEE_X96,
//                 liquidationFeeSplitX96: LIQUIDATION_FEE_SPLIT_X96
//             }),
//             marginBounds: MARGIN_BOUNDS,
//             leverageBounds: LEVERAGE_BOUNDS,
//             fundingInterval: FUNDING_INTERVAL,
//             tickSpacing: TICK_SPACING,
//             startingSqrtPriceX96: STARTING_SQRT_PRICE_X96,
//             initialCardinalityNext: INITIAL_CARDINALITY_NEXT,
//             twapWindow: TWAP_WINDOW,
//             priceImpactBandX96: PRICE_IMPACT_BAND_X96,
//             makerLockupPeriod: MAKER_LOCKUP_PERIOD,
//             marketDeathThresholdX96: MARKET_DEATH_THRESHOLD_X96
//         });

//         vm.startPrank(perpCreator);
//         usdc.mint(perpCreator, 1_000_000);
//         usdc.approve(address(perpHook), 1_000_000);
//         poolId = perpHook.createPerp(createPerpParams);
//         vm.stopPrank();

//         (uint160 sqrtPriceX96,,,) = manager.getSlot0(poolId);
//         int24 tick = TickMath.getTickAtSqrtPrice(sqrtPriceX96);

//         skip(TWAP_WINDOW);

//         console2.log("perp created");
//         console2.log("sqrtPriceX96", sqrtPriceX96);
//         console2.log("priceX96", Perp.sqrtPriceX96ToPriceX96(sqrtPriceX96));
//         console2.log("current tick", tick);
//         console2.log("mark twap", perpHook.getTWAP(poolId, TWAP_WINDOW));
//         console2.log("index twap", ITWAPBeacon(address(beacon)).getTWAP(TWAP_WINDOW));
//         console2.log();
//     }

//     function testInformal() public {
//         vm.startPrank(maker1);

//         usdc.mint(maker1, 100e6);
//         usdc.approve(address(perpHook), 100e6);

//         int24 tickLower = TickMath.getTickAtSqrtPrice(SQRT_5_X96);
//         tickLower = (tickLower / TICK_SPACING) * TICK_SPACING; // round to the nearest ticks

//         int24 tickUpper = TickMath.getTickAtSqrtPrice(SQRT_95_X96);
//         tickUpper = (tickUpper / TICK_SPACING) * TICK_SPACING; // round to the nearest tick

//         uint128 liquidity = LiquidityAmounts.getLiquidityForAmount1(SQRT_5_X96, SQRT_95_X96, 1000e18);

//         Params.OpenMakerPositionParams memory openMakerPositionParams = Params.OpenMakerPositionParams({
//             margin: 100e6,
//             liquidity: liquidity,
//             tickLower: tickLower,
//             tickUpper: tickUpper,
//             maxAmount0In: Perp.UINT128_MAX,
//             maxAmount1In: Perp.UINT128_MAX,
//             expiryWindow: 20
//         });

//         uint256 makerPosId = perpHook.openMakerPosition(poolId, openMakerPositionParams);

//         Positions.MakerInfo memory makerPos = perpHook.getMakerPosition(poolId, makerPosId);

//         (uint160 startingSqrtPriceX96,,,) = manager.getSlot0(poolId);

//         uint256 notional = Perp.calculateMakerNotional(startingSqrtPriceX96, SQRT_5_X96, SQRT_95_X96, liquidity);

//         uint256 makerLeverageX96 = FullMath.mulDiv(notional, FixedPoint96.Q96, makerPos.margin.scale6To18());

//         console2.log("maker opens position with id", makerPosId);
//         console2.log("holder", makerPos.holder);
//         console2.log("tickLower", makerPos.tickLower);
//         console2.log("tickUpper", makerPos.tickUpper);
//         console2.log("sqrtPriceLowerX96", makerPos.sqrtPriceLowerX96);
//         console2.log("sqrtPriceUpperX96", makerPos.sqrtPriceUpperX96);
//         console2.log("priceLowerX96", Perp.sqrtPriceX96ToPriceX96(makerPos.sqrtPriceLowerX96));
//         console2.log("priceUpperX96", Perp.sqrtPriceX96ToPriceX96(makerPos.sqrtPriceUpperX96));
//         console2.log("margin", makerPos.margin);
//         console2.log("liquidity", makerPos.liquidity);
//         console2.log("perpsBorrowed", makerPos.perpsBorrowed);
//         console2.log("usdBorrowed", makerPos.usdBorrowed);
//         console2.log("notional", notional);
//         console2.log("leverageX96", makerLeverageX96);
//         console2.log("entryTwPremiumX96", makerPos.entryTwPremiumX96);
//         console2.log("entryTwPremiumDivBySqrtPriceX96", makerPos.entryTwPremiumDivBySqrtPriceX96);
//         console2.log("mark twap", perpHook.getTWAP(poolId, TWAP_WINDOW));
//         console2.log("index twap", ITWAPBeacon(address(beacon)).getTWAP(TWAP_WINDOW));
//         console2.log();

//         vm.stopPrank();
//         vm.startPrank(taker1);

//         usdc.mint(taker1, 20e6);
//         usdc.approve(address(perpHook), 20e6);

//         uint256 taker1LeverageX96 = 2 * FixedPoint96.Q96;

//         Params.OpenTakerPositionParams memory openTaker1PositionParams = Params.OpenTakerPositionParams({
//             isLong: true,
//             margin: 10e6,
//             leverageX96: taker1LeverageX96,
//             minAmount0Out: 0,
//             maxAmount0In: Perp.UINT128_MAX,
//             expiryWindow: 20
//         });

//         uint256 taker1PosId = perpHook.openTakerPosition(poolId, openTaker1PositionParams);

//         Positions.TakerInfo memory taker1Pos = perpHook.getTakerPosition(poolId, taker1PosId);

//         (uint160 postTaker1LongSqrtPriceX96,,,) = manager.getSlot0(poolId);

//         console2.log("taker1 longs with id", taker1PosId);
//         console2.log("holder", taker1Pos.holder);
//         console2.log("isLong", taker1Pos.isLong);
//         console2.log("size", taker1Pos.size);
//         console2.log("margin", taker1Pos.margin);
//         console2.log("entryValue", taker1Pos.entryValue);
//         console2.log("entryTwPremiumX96", taker1Pos.entryTwPremiumX96);
//         console2.log("leverageX96", taker1LeverageX96);
//         console2.log("new sqrtPriceX96", postTaker1LongSqrtPriceX96);
//         console2.log("new priceX96", Perp.sqrtPriceX96ToPriceX96(postTaker1LongSqrtPriceX96));
//         console2.log("mark twap", perpHook.getTWAP(poolId, TWAP_WINDOW));
//         console2.log("index twap", ITWAPBeacon(address(beacon)).getTWAP(TWAP_WINDOW));
//         console2.log();

//         vm.stopPrank();

//         vm.prank(beaconOwner);
//         beacon.updateData(bytes(""), bytes(abi.encode(NUMBER_45_X96)));
//         vm.stopPrank();

//         console2.log("index price decreases to 45");
//         console2.log();

//         vm.stopPrank();

//         skip(30 minutes);

//         console2.log("30 minutes passes");
//         console2.log("mark twap", perpHook.getTWAP(poolId, TWAP_WINDOW));
//         console2.log("index twap", ITWAPBeacon(address(beacon)).getTWAP(TWAP_WINDOW));
//         console2.log();

//         vm.startPrank(taker2);

//         usdc.mint(taker2, 20e6);
//         usdc.approve(address(perpHook), 20e6);

//         uint256 taker2LeverageX96 = 1 * FixedPoint96.Q96 / 2;

//         Params.OpenTakerPositionParams memory openTaker2PositionParams = Params.OpenTakerPositionParams({
//             isLong: false,
//             margin: 20e6,
//             leverageX96: taker2LeverageX96,
//             minAmount0Out: 0,
//             maxAmount0In: Perp.UINT128_MAX,
//             expiryWindow: 20
//         });

//         uint256 taker2PosId = perpHook.openTakerPosition(poolId, openTaker2PositionParams);

//         Positions.TakerInfo memory taker2Pos = perpHook.getTakerPosition(poolId, taker2PosId);

//         (uint160 postTaker2ShortSqrtPriceX96,,,) = manager.getSlot0(poolId);

//         console2.log("taker2 shorts with id", taker2PosId);
//         console2.log("holder", taker2Pos.holder);
//         console2.log("isLong", taker2Pos.isLong);
//         console2.log("size", taker2Pos.size);
//         console2.log("margin", taker2Pos.margin);
//         console2.log("entryValue", taker2Pos.entryValue);
//         console2.log("entryTwPremiumX96", taker2Pos.entryTwPremiumX96);
//         console2.log("leverageX96", taker2LeverageX96);
//         console2.log("new sqrtPriceX96", postTaker2ShortSqrtPriceX96);
//         console2.log("new priceX96", Perp.sqrtPriceX96ToPriceX96(postTaker2ShortSqrtPriceX96));
//         console2.log("mark twap", perpHook.getTWAP(poolId, TWAP_WINDOW));
//         console2.log("index twap", ITWAPBeacon(address(beacon)).getTWAP(TWAP_WINDOW));
//         console2.log();

//         vm.stopPrank();

//         vm.prank(beaconOwner);
//         beacon.updateData(bytes(""), bytes(abi.encode(NUMBER_55_X96)));
//         vm.stopPrank();

//         console2.log("index price increases to 55");
//         console2.log();

//         vm.stopPrank();

//         skip(15 minutes);

//         console2.log("15 minutes passes");
//         console2.log("mark twap", perpHook.getTWAP(poolId, TWAP_WINDOW));
//         console2.log("index twap", ITWAPBeacon(address(beacon)).getTWAP(TWAP_WINDOW));
//         console2.log();

//         vm.startPrank(taker1);

//         (int256 taker1Pnl, int256 taker1Funding, int256 taker1EffectiveMargin, bool taker1IsLiquidatable) =
//             perpHook.liveTakerDetails(poolId, taker1PosId);
//         console2.log("liveTakerDetails before state change");
//         console2.log("taker1 pnl", taker1Pnl);
//         console2.log("taker1 funding", taker1Funding);
//         console2.log("taker1 effectiveMargin", taker1EffectiveMargin);
//         console2.log("taker1 isLiquidatable", taker1IsLiquidatable);
//         console2.log();

//         Params.ClosePositionParams memory closeTaker1PositionParams = Params.ClosePositionParams({
//             posId: taker1PosId,
//             minAmount1Out: 0,
//             maxAmount1In: Perp.UINT128_MAX,
//             expiryWindow: 20
//         });
//         perpHook.closeTakerPosition(poolId, closeTaker1PositionParams);

//         console2.log("taker1 closes position with id", taker1PosId);
//         console2.log("taker1 balance", usdc.balanceOf(taker1));
//         console2.log("mark twap", perpHook.getTWAP(poolId, TWAP_WINDOW));
//         console2.log("index twap", ITWAPBeacon(address(beacon)).getTWAP(TWAP_WINDOW));
//         console2.log();

//         vm.stopPrank();

//         vm.prank(beaconOwner);
//         beacon.updateData(bytes(""), bytes(abi.encode(NUMBER_45_X96)));
//         vm.stopPrank();

//         console2.log("index price decreases to 45");
//         console2.log();

//         vm.stopPrank();

//         skip(30 minutes);

//         console2.log("30 minutes passes");
//         console2.log("mark twap", perpHook.getTWAP(poolId, TWAP_WINDOW));
//         console2.log("index twap", ITWAPBeacon(address(beacon)).getTWAP(TWAP_WINDOW));
//         console2.log();

//         vm.startPrank(taker2);

//         (int256 taker2Pnl, int256 taker2Funding, int256 taker2EffectiveMargin, bool taker2IsLiquidatable) =
//             perpHook.liveTakerDetails(poolId, taker2PosId);
//         console2.log("liveTakerDetails before state change");
//         console2.log("taker2 pnl", taker2Pnl);
//         console2.log("taker2 funding", taker2Funding);
//         console2.log("taker2 effectiveMargin", taker2EffectiveMargin);
//         console2.log("taker2 isLiquidatable", taker2IsLiquidatable);
//         console2.log();

//         Params.ClosePositionParams memory closeTaker2PositionParams = Params.ClosePositionParams({
//             posId: taker2PosId,
//             minAmount1Out: 0,
//             maxAmount1In: Perp.UINT128_MAX,
//             expiryWindow: 20
//         });
//         perpHook.closeTakerPosition(poolId, closeTaker2PositionParams);

//         console2.log("taker2 closes position with id", taker2PosId);
//         console2.log("taker2 balance", usdc.balanceOf(taker2));
//         console2.log("mark twap", perpHook.getTWAP(poolId, TWAP_WINDOW));
//         console2.log("index twap", ITWAPBeacon(address(beacon)).getTWAP(TWAP_WINDOW));
//         console2.log();

//         vm.stopPrank();
//         vm.startPrank(maker1);

//         (int256 maker1Pnl, int256 maker1Funding, int256 maker1EffectiveMargin, bool maker1IsLiquidatable) =
//             perpHook.liveMakerDetails(poolId, makerPosId);
//         console2.log("liveMakerDetails before state change");
//         console2.log("maker1 pnl", maker1Pnl);
//         console2.log("maker1 funding", maker1Funding);
//         console2.log("maker1 effectiveMargin", maker1EffectiveMargin);
//         console2.log("maker1 isLiquidatable", maker1IsLiquidatable);
//         console2.log();

//         Params.ClosePositionParams memory closeMaker1PositionParams = Params.ClosePositionParams({
//             posId: makerPosId,
//             minAmount1Out: 0,
//             maxAmount1In: Perp.UINT128_MAX,
//             expiryWindow: 20
//         });
//         perpHook.closeMakerPosition(poolId, closeMaker1PositionParams);

//         console2.log("maker closes position with id", makerPosId);
//         console2.log("maker balance", usdc.balanceOf(maker1));
//         console2.log("mark twap", perpHook.getTWAP(poolId, TWAP_WINDOW));
//         console2.log("index twap", ITWAPBeacon(address(beacon)).getTWAP(TWAP_WINDOW));
//         console2.log();

//         vm.stopPrank();
//         vm.startPrank(perpCreator);
//         console2.log("perp creator balance", usdc.balanceOf(perpCreator));
//         vm.stopPrank();

//         console2.log("perp hook balance", usdc.balanceOf(address(perpHook)));
//         (,, address vault,,,,,,,,,,,,,,,,,,) = perpHook.perps(poolId);
//         console2.log("perp vault balance", usdc.balanceOf(vault));
//         console2.log("creation fee recipient balance", usdc.balanceOf(creationFeeRecipient));
//         console2.log("mark twap", perpHook.getTWAP(poolId, TWAP_WINDOW));
//         console2.log("index twap", ITWAPBeacon(address(beacon)).getTWAP(TWAP_WINDOW));
//         console2.log();

//         vm.startPrank(maker1);

//         usdc.mint(maker1, 100e6);
//         usdc.approve(address(perpHook), 100e6);

//         liquidity = LiquidityAmounts.getLiquidityForAmount1(SQRT_5_X96, SQRT_95_X96, 10e18);

//         openMakerPositionParams = Params.OpenMakerPositionParams({
//             margin: 10e6,
//             liquidity: liquidity,
//             tickLower: tickLower,
//             tickUpper: tickUpper,
//             maxAmount0In: Perp.UINT128_MAX,
//             maxAmount1In: Perp.UINT128_MAX,
//             expiryWindow: 20
//         });

//         for (uint256 i = 0; i < 10; i++) {
//             uint256 testMakerPosId = perpHook.openMakerPosition(poolId, openMakerPositionParams);
//             console2.log("maker opens position with id", testMakerPosId);
//         }

//         vm.stopPrank();
//     }
// }
