// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {PerpManager} from "../src/PerpManager.sol";
import {OwnableBeacon} from "../src/beacons/ownable/OwnableBeacon.sol";
import {IPerpManager} from "../src/interfaces/IPerpManager.sol";
import {IBeacon} from "../src/interfaces/beacons/IBeacon.sol";

import {IMarginRatios} from "../src/interfaces/modules/IMarginRatios.sol";
import {SCALE_1E6} from "../src/libraries/Constants.sol";
import "../src/libraries/Constants.sol";
import {SignedMath} from "../src/libraries/SignedMath.sol";
import {Fees} from "../src/modules/Fees.sol";
import {Lockup} from "../src/modules/Lockup.sol";
import {MarginRatios} from "../src/modules/MarginRatios.sol";
import {SqrtPriceImpactLimit} from "../src/modules/SqrtPriceImpactLimit.sol";
import {DeployPoolManager} from "./utils/DeployPoolManager.sol";
import {TestnetUSDC} from "./utils/TestnetUSDC.sol";
import {ERC721} from "@solady/src/tokens/ERC721.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolId, PoolKey} from "@uniswap/v4-core/src/types/PoolId.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {console2} from "forge-std/console2.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {SafeTransferLib} from "solady/utils/SafeTransferLib.sol";

contract PerpManagerTest is DeployPoolManager {
    using SafeCastLib for *;
    using FixedPointMathLib for *;

    uint256 public constant NUM_50_X96 = 3961408125713216879677197516800;

    uint160 public constant SQRT_1_X96 = 79228162514264337593543950336;
    uint160 public constant SQRT_40_X96 = 501082896750095862372827603139;
    uint160 public constant SQRT_49_X96 = 554597137599850363154807652352;
    uint160 public constant SQRT_50_X96 = 560227709747861399187319382275;
    uint160 public constant SQRT_51_X96 = 565802252120580303859488394989;
    uint160 public constant SQRT_60_X96 = 613698707936721051257405563936;
    uint160 public constant SQRT_100_X96 = 792281625142643375935439503360;

    uint24 public constant ZERO_POINT_ONE_PERCENT = 0.001e6;
    uint24 public constant TEN_PERCENT = 0.1e6;

    uint16 public constant INITIAL_CARDINALITY_CAP = 50;
    uint256 public constant MAX_OPENING_MARGIN = 1000e6;
    uint256 public constant MIN_NOTIONAL_TAKER_VALUE = 12e6;
    uint256 public constant MAX_NOTIONAL_TAKER_VALUE = 200e6;

    address public immutable OWNER = makeAddr("owner");
    address public immutable MAKER1 = makeAddr("maker1");
    address public immutable MAKER2 = makeAddr("maker2");
    address public immutable TAKER1 = makeAddr("taker1");
    address public immutable TAKER2 = makeAddr("taker2");

    PerpManager public perpManager;
    PoolId public perpId;
    IPerpManager.PerpConfig public perpConfig;

    function setUp() public {
        deployPoolManager();
        deployCodeTo("TestnetUSDC.sol", "", USDC);
        perpManager = new PerpManager(OWNER);

        perpConfig.beacon = address(new OwnableBeacon(OWNER, NUM_50_X96, INITIAL_CARDINALITY_CAP));
        perpConfig.fees = new Fees(address(perpManager));
        perpConfig.marginRatios = new MarginRatios();
        perpConfig.lockupPeriod = new Lockup();
        perpConfig.sqrtPriceImpactLimit = new SqrtPriceImpactLimit();

        vm.startPrank(OWNER);

        perpManager.registerFeesModule(perpConfig.fees);
        perpManager.registerMarginRatiosModule(perpConfig.marginRatios);
        perpManager.registerLockupPeriodModule(perpConfig.lockupPeriod);
        perpManager.registerSqrtPriceImpactLimitModule(perpConfig.sqrtPriceImpactLimit);

        perpManager.setProtocolFee(ZERO_POINT_ONE_PERCENT);

        perpId = perpManager.createPerp(
            IPerpManager.CreatePerpParams({
                beacon: perpConfig.beacon,
                fees: perpConfig.fees,
                marginRatios: perpConfig.marginRatios,
                lockupPeriod: perpConfig.lockupPeriod,
                sqrtPriceImpactLimit: perpConfig.sqrtPriceImpactLimit,
                startingSqrtPriceX96: SQRT_50_X96
            })
        );

        (PoolKey memory key, address creator, address vault,,,,,) = perpManager.cfgs(perpId);

        perpConfig.key = key;
        perpConfig.creator = creator;
        perpConfig.vault = vault;

        console2.log("PerpManager: ", address(perpManager));
        console2.log("Beacon: ", perpConfig.beacon);
        console2.log("Fees: ", address(perpConfig.fees));
        console2.log("MarginRatios: ", address(perpConfig.marginRatios));
        console2.log("LockupPeriod: ", address(perpConfig.lockupPeriod));
        console2.log("SqrtPriceImpactLimit: ", address(perpConfig.sqrtPriceImpactLimit));
        console2.log();

        console2.log("PerpId: ", vm.toString(PoolId.unwrap(perpId)));
        printMarkAndIndex();
        console2.log();

        vm.stopPrank();
    }

    function testFuzz_OpenMakerPosition(uint256 margin, int24 tickLower, int24 tickUpper) public {
        openMakerPosition(margin, tickLower, tickUpper);
    }

    function testFuzz_OpenTakerPosition(uint24 marginRatio, uint256 notional, bool isLong) public {
        int24 tickLower = TickMath.getTickAtSqrtPrice(SQRT_40_X96);
        int24 tickUpper = TickMath.getTickAtSqrtPrice(SQRT_60_X96);
        openMakerPosition(MAX_OPENING_MARGIN, tickLower, tickUpper);

        openTakerPosition(marginRatio, notional, isLong);
    }

    function testFuzz_AdjustTakerNotional(uint24 marginRatio, uint256 notional, bool isLong, int256 perpDelta) public {
        int24 tickLower1 = TickMath.getTickAtSqrtPrice(SQRT_40_X96);
        int24 tickUpper1 = TickMath.getTickAtSqrtPrice(SQRT_60_X96);
        (, IPerpManager.Position memory makerPos1) = openMakerPosition(MAX_OPENING_MARGIN, tickLower1, tickUpper1);

        int24 tickLower2 = TickMath.getTickAtSqrtPrice(SQRT_1_X96);
        int24 tickUpper2 = TickMath.getTickAtSqrtPrice(SQRT_100_X96);
        (, IPerpManager.Position memory makerPos2) = openMakerPosition(MAX_OPENING_MARGIN, tickLower2, tickUpper2);

        (uint256 takerPosId,) = openTakerPosition(marginRatio, notional, isLong);
        vm.warp(1 hours);
        adjustNotional(takerPosId, perpDelta);
    }

    function testFuzz_AdjustMakerMargin(uint256 margin, int24 tickLower, int24 tickUpper, uint256 newMarginRatio)
        public
    {
        (uint256 makerPosId, IPerpManager.Position memory makerPos) = openMakerPosition(margin, tickLower, tickUpper);
        vm.warp(makerPos.makerDetails.unlockTimestamp);
        adjustMargin(makerPosId, newMarginRatio);
    }

    function testFuzz_AdjustTakerMargin(uint24 marginRatio, uint256 notional, bool isLong, uint256 newMarginRatio)
        public
    {
        int24 tickLower = TickMath.getTickAtSqrtPrice(SQRT_40_X96);
        int24 tickUpper = TickMath.getTickAtSqrtPrice(SQRT_60_X96);
        (, IPerpManager.Position memory makerPos) = openMakerPosition(MAX_OPENING_MARGIN, tickLower, tickUpper);

        (uint256 takerPosId,) = openTakerPosition(marginRatio, notional, isLong);
        adjustMargin(takerPosId, newMarginRatio);
    }

    function testFuzz_CloseMakerPosition(uint256 margin, int24 tickLower, int24 tickUpper) public {
        (uint256 makerPosId, IPerpManager.Position memory makerPos) = openMakerPosition(margin, tickLower, tickUpper);
        vm.warp(makerPos.makerDetails.unlockTimestamp);
        closePosition(makerPosId);
    }

    function testFuzz_CloseTakerPosition(uint24 marginRatio, uint256 notional, bool isLong) public {
        int24 tickLower = TickMath.getTickAtSqrtPrice(SQRT_40_X96);
        int24 tickUpper = TickMath.getTickAtSqrtPrice(SQRT_60_X96);
        (, IPerpManager.Position memory makerPos) = openMakerPosition(MAX_OPENING_MARGIN, tickLower, tickUpper);

        (uint256 takerPosId,) = openTakerPosition(marginRatio, notional, isLong);
        vm.warp(makerPos.makerDetails.unlockTimestamp);
        closePosition(takerPosId);
    }

    function openMakerPosition(uint256 margin, int24 tickLower, int24 tickUpper)
        internal
        returns (uint256 makerPosId, IPerpManager.Position memory makerPos)
    {
        margin = bound(margin, MIN_OPENING_MARGIN, MAX_OPENING_MARGIN);
        console2.log("Margin: %6e", margin);

        int24 tickAtSqrtPrice = TickMath.getTickAtSqrtPrice(SQRT_50_X96);
        tickLower = bound(tickLower, TickMath.getTickAtSqrtPrice(SQRT_1_X96), tickAtSqrtPrice).toInt24();
        tickUpper = bound(tickUpper, tickAtSqrtPrice, TickMath.getTickAtSqrtPrice(SQRT_100_X96)).toInt24();

        (PoolKey memory key,,,,,,,) = perpManager.cfgs(perpId);
        int24 tickSpacing = key.tickSpacing;
        tickLower = (tickLower / tickSpacing) * tickSpacing - tickSpacing;
        tickUpper = (tickUpper / tickSpacing) * tickSpacing + tickSpacing;
        console2.log("Tick Lower: ", tickLower);
        console2.log("Tick Upper: ", tickUpper);

        uint128 liquidity = LiquidityAmounts.getLiquidityForAmount1(
            TickMath.getSqrtPriceAtTick(tickLower), TickMath.getSqrtPriceAtTick(tickUpper), margin
        );
        vm.assume(liquidity != 0);
        console2.log("Liquidity: ", liquidity);

        (uint256 amount0, uint256 amount1) = LiquidityAmounts.getAmountsForLiquidity(
            SQRT_50_X96, TickMath.getSqrtPriceAtTick(tickLower), TickMath.getSqrtPriceAtTick(tickUpper), liquidity
        );
        console2.log("Amount0: %6e", amount0);
        console2.log("Amount1: %6e", amount1);

        IPerpManager.OpenMakerPositionParams memory params = IPerpManager.OpenMakerPositionParams({
            holder: MAKER1,
            margin: margin,
            liquidity: liquidity,
            tickLower: tickLower,
            tickUpper: tickUpper,
            maxAmt0In: type(uint128).max,
            maxAmt1In: type(uint128).max
        });

        deal(USDC, MAKER1, margin);

        vm.startPrank(MAKER1);

        SafeTransferLib.safeApprove(USDC, address(perpManager), margin);
        makerPosId = perpManager.openMakerPos(perpId, params);

        vm.stopPrank();

        assertGt(makerPosId, 0);
        makerPos = position(makerPosId);

        assertEq(ERC721(perpManager).ownerOf(makerPosId), MAKER1);

        assertGe(makerPos.margin, MIN_OPENING_MARGIN);
        assertLe(makerPos.margin, MAX_OPENING_MARGIN);
        assertEq(makerPos.margin, margin);

        assertEq(makerPos.entryPerpDelta, -int256(amount0) - 1);
        assertEq(makerPos.entryUsdDelta, -int256(amount1) - 1);

        // TODO: change to check these are the same as before opening
        assertEq(makerPos.entryCumlFundingX96, 0);
        assertEq(makerPos.entryCumlBadDebtX96, 0);

        // TODO: add liquidation margin ratio assert

        assertEq(makerPos.makerDetails.unlockTimestamp, this.time() + perpConfig.lockupPeriod.lockupPeriod(perpConfig));

        assertEq(makerPos.makerDetails.tickLower, tickLower);
        assertEq(makerPos.makerDetails.tickUpper, tickUpper);

        assertEq(makerPos.makerDetails.liquidity, liquidity);

        // TODO: change to check these are the same as before opening
        assertEq(makerPos.makerDetails.entryCumlFundingBelowX96, 0);
        assertEq(makerPos.makerDetails.entryCumlFundingWithinX96, 0);
        assertEq(makerPos.makerDetails.entryCumlFundingDivSqrtPWithinX96, 0);

        console2.log("Maker Position ", makerPosId);
        printMakerPosition(makerPosId);
        console2.log();
    }

    function openTakerPosition(uint24 marginRatio, uint256 notional, bool isLong)
        internal
        returns (uint256 takerPosId, IPerpManager.Position memory takerPos)
    {
        IMarginRatios.MarginRatios memory marginRatios = perpConfig.marginRatios.marginRatios(perpConfig, false);
        console2.log("minMarginRatio: %6e", marginRatios.min);
        console2.log("maxMarginRatio: %6e", marginRatios.max);
        console2.log("liqMarginRatio: %6e", marginRatios.liq);
        // add 2% to minMarginRatio to account for fees increasing opening leverage
        marginRatio = bound(marginRatio, marginRatios.min + TEN_PERCENT, marginRatios.max - TEN_PERCENT).toUint24();
        console2.log("Taker Margin Ratio: %6e", marginRatio);

        uint256 levX96 = FixedPointMathLib.fullMulDiv(UINT_Q96, SCALE_1E6, marginRatio);
        console2.log("levX96: %6e", x96toE6(levX96));

        // TODO: use a simulate function to get max and mins to use so that we don't hit price limits
        notional = bound(notional, MIN_NOTIONAL_TAKER_VALUE, MAX_NOTIONAL_TAKER_VALUE);
        console2.log("Taker Notional: %6e", notional);

        uint128 margin = FixedPointMathLib.fullMulDiv(notional, marginRatio, SCALE_1E6).toUint128();
        console2.log("Taker Margin: %6e", margin);

        IPerpManager.OpenTakerPositionParams memory takerParams = IPerpManager.OpenTakerPositionParams({
            holder: TAKER1,
            isLong: isLong,
            margin: margin,
            levX96: levX96,
            unspecifiedAmountLimit: isLong ? 0 : type(uint128).max
        });

        deal(USDC, TAKER1, margin);

        vm.startPrank(TAKER1);

        SafeTransferLib.safeApprove(USDC, address(perpManager), margin);
        takerPosId = perpManager.openTakerPos(perpId, takerParams);

        vm.stopPrank();

        assertGt(takerPosId, 0);

        takerPos = position(takerPosId);

        assertEq(ERC721(perpManager).ownerOf(takerPosId), TAKER1);

        assertGe(takerPos.margin, MIN_OPENING_MARGIN);
        assertLe(takerPos.margin, MAX_OPENING_MARGIN);
        assertLe(takerPos.margin, margin); // TODO: more specific check calculating fees

        if (isLong) assertGt(takerPos.entryPerpDelta, 0);
        else assertLt(takerPos.entryPerpDelta, 0);
        // TODO: more specific check calculating fees
        assertLe(takerPos.entryUsdDelta.abs(), notional);

        // TODO: change to check these are the same as before opening
        assertEq(takerPos.entryCumlFundingX96, 0);
        assertEq(takerPos.entryCumlBadDebtX96, 0);

        assertEq(takerPos.marginRatios.liq, marginRatios.liq);

        assertEq(takerPos.makerDetails.unlockTimestamp, 0);
        assertEq(takerPos.makerDetails.tickLower, 0);
        assertEq(takerPos.makerDetails.tickUpper, 0);
        assertEq(takerPos.makerDetails.liquidity, 0);
        assertEq(takerPos.makerDetails.entryCumlFundingBelowX96, 0);
        assertEq(takerPos.makerDetails.entryCumlFundingWithinX96, 0);
        assertEq(takerPos.makerDetails.entryCumlFundingDivSqrtPWithinX96, 0);

        console2.log("Taker Position ", takerPosId);
        printTakerPosition(takerPosId, takerPos);
        console2.log();
    }

    function adjustNotional(uint256 posId, int256 perpDelta) internal {
        IPerpManager.Position memory pos = position(posId);
        address holder = ERC721(perpManager).ownerOf(posId);

        perpDelta = bound(perpDelta, -0.01e6, 0.01e6);
        console2.log("bound perpDelta: %6e", perpDelta);

        vm.startPrank(holder);

        if (perpDelta == 0) vm.expectRevert(IPerpManager.ZeroDelta.selector);

        perpManager.adjustNotional(
            IPerpManager.AdjustNotionalParams({
                posId: posId,
                perpDelta: perpDelta,
                usdLimit: perpDelta > 0 ? type(uint128).max : 0
            })
        );

        // TODO: add asserts

        vm.stopPrank();
    }

    function adjustMargin(uint256 posId, uint256 marginRatio) internal {
        IPerpManager.Position memory pos = position(posId);
        bool isMaker = pos.makerDetails.liquidity > 0;

        marginRatio = bound(
            marginRatio, pos.marginRatios.min + ZERO_POINT_ONE_PERCENT, pos.marginRatios.max - ZERO_POINT_ONE_PERCENT
        );

        (uint160 sqrtPriceX96,,,) = StateLibrary.getSlot0(POOL_MANAGER, perpConfig.key.toId());
        uint256 priceX96 = sqrtPriceX96.fullMulDiv(sqrtPriceX96, UINT_Q96);

        uint256 notional = pos.entryPerpDelta.abs().fullMulDiv(priceX96, UINT_Q96);
        if (isMaker) notional += pos.entryUsdDelta.abs();

        uint256 newMargin = notional.fullMulDiv(marginRatio, SCALE_1E6);
        int256 marginDelta = newMargin.toInt256() - pos.margin.toInt256();

        address holder = ERC721(perpManager).ownerOf(posId);
        vm.startPrank(holder);

        if (marginDelta > 0) {
            deal(USDC, holder, marginDelta.abs());
            SafeTransferLib.safeApprove(USDC, address(perpManager), marginDelta.abs());
        }

        if (marginDelta == 0) vm.expectRevert(IPerpManager.InvalidMargin.selector);
        if (newMargin < MIN_OPENING_MARGIN) vm.expectRevert(IPerpManager.InvalidMargin.selector);

        perpManager.adjustMargin(IPerpManager.AdjustMarginParams({posId: posId, marginDelta: marginDelta}));

        // TODO: add asserts

        vm.stopPrank();
    }

    function closePosition(uint256 posId) internal {
        vm.startPrank(ERC721(perpManager).ownerOf(posId));

        perpManager.closePosition(
            IPerpManager.ClosePositionParams({posId: posId, minAmt0Out: 0, minAmt1Out: 0, maxAmt1In: type(uint128).max})
        );

        // TODO: add asserts

        vm.stopPrank();
    }

    /* UTILITY FUNCTIONS */

    // this is a workaround via ir caching block.timestamp
    function time() external view returns (uint256) {
        return block.timestamp;
    }

    function printMarkAndIndex() internal view {
        (uint160 sqrtPriceX96,,,) = StateLibrary.getSlot0(POOL_MANAGER, perpId);
        uint256 priceX96 = FixedPointMathLib.fullMulDiv(sqrtPriceX96, sqrtPriceX96, UINT_Q96);
        uint256 priceWad = FixedPointMathLib.mulDiv(priceX96, SCALE_1E6, UINT_Q96);
        console2.log("Price: %6e", priceWad);

        uint256 indexPriceX96 = IBeacon(perpConfig.beacon).data();
        console2.log("Index Price: %6e", x96toE6(indexPriceX96));
    }

    function x96toE6(uint256 x96) internal pure returns (uint256) {
        return FixedPointMathLib.mulDiv(x96, SCALE_1E6, UINT_Q96);
    }

    function x96toE6(int256 x96) internal pure returns (int256) {
        return SignedMath.fullMulDivSigned(x96, SCALE_1E6.toInt256(), UINT_Q96);
    }

    function position(uint256 posId) internal view returns (IPerpManager.Position memory pos) {
        (
            pos.perpId,
            pos.margin,
            pos.entryPerpDelta,
            pos.entryUsdDelta,
            pos.entryCumlFundingX96,
            pos.entryCumlBadDebtX96,
            pos.entryCumlUtilizationX96,
            pos.marginRatios,
            pos.makerDetails
        ) = perpManager.positions(posId);
    }

    function printMakerPosition(uint256 posId) internal view {
        IPerpManager.Position memory pos = position(posId);
        printTakerPosition(posId, pos);
        IPerpManager.MakerDetails memory makerDetails = pos.makerDetails;
        console2.log("Unlock Timestamp: ", makerDetails.unlockTimestamp);
        console2.log("Tick Lower: ", makerDetails.tickLower);
        console2.log("Tick Upper: ", makerDetails.tickUpper);
        console2.log("Liquidity: ", makerDetails.liquidity);
        console2.log("Entry Cuml Funding Below: %6e", x96toE6(makerDetails.entryCumlFundingBelowX96));
        console2.log("Entry Cuml Funding Within: %6e", x96toE6(makerDetails.entryCumlFundingWithinX96));
        console2.log("Entry Cuml Funding / SqrtP Within: %6e", x96toE6(makerDetails.entryCumlFundingDivSqrtPWithinX96));
    }

    function printTakerPosition(uint256 posId, IPerpManager.Position memory pos) internal view {
        console2.log("Holder: ", ERC721(perpManager).ownerOf(posId));
        console2.log("Margin: %6e", pos.margin);
        console2.log("Entry Perp Delta: %6e", pos.entryPerpDelta);
        console2.log("Entry Usd Delta: %6e", pos.entryUsdDelta);
        console2.log("Entry Cuml Funding: %6e", x96toE6(pos.entryCumlFundingX96));
        console2.log("Entry Cuml Bad Debt: %6e", x96toE6(pos.entryCumlBadDebtX96));
        console2.log("Min Margin Ratio: %6e", pos.marginRatios.min);
        console2.log("Max Margin Ratio: %6e", pos.marginRatios.max);
        console2.log("Liquidation Margin Ratio: %6e", pos.marginRatios.liq);
    }
}
