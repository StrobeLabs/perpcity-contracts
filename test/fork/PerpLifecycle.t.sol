// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { LiquidityAmounts } from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { ARBITRUM_POOL_MANAGER, ARBITRUM_USDC } from "src/config/ExternalAddresses.sol";
import { IPerp } from "src/interfaces/IPerp.sol";
import { IWithdrawalController } from "src/interfaces/IWithdrawalController.sol";
import { Q96, TICK_SPACING } from "src/libraries/Constants.sol";
import { Errors } from "src/libraries/Errors.sol";
import {
    Maker,
    AdjustTakerParams,
    MoveMakerParams,
    OpenInterest,
    OpenMakerParams,
    Position,
    PositionPreview,
    Taker
} from "src/libraries/Structs.sol";

import { ConfigurableBeacon } from "../mocks/Beacon.sol";

import { BaseFork } from "./BaseFork.sol";

/// @notice Shared market lifecycles with illustrative liquidity, collateral and oracle paths.
/// @dev Published observations are supplied at the oracle boundary; updater processing is tested upstream.
contract PerpLifecycleTest is BaseFork {
    using FixedPointMathLib for uint256;
    using FixedPointMathLib for int256;

    struct MarketConfig {
        uint256 index;
        uint128 seedMargin;
        int24 rangeHalfWidth;
        Observation[] normal;
        Observation[] stress;
        uint128 stressMargin;
        uint128 rescueMargin;
    }

    struct Observation {
        uint256 index;
        uint32 elapsed;
    }

    struct ScenarioConfig {
        uint128 longNotional;
        uint128 shortNotional;
        uint128 takerMargin;
    }

    struct MarketState {
        uint256 makerLiquidity;
        OpenInterest openInterest;
        uint256 custody;
        uint256 seedId;
    }

    struct ScenarioState {
        uint256 makerId;
        uint256 longId;
        uint256 shortId;
        uint128 makerLiquidity;
        uint128 longAmount;
        uint128 shortAmount;
        uint256 openingVolume;
    }

    struct MoveState {
        Maker maker;
        uint256 nextPosId;
        uint256 wallet;
        PositionPreview preview;
    }

    /// @notice Positions adjust and exit as small traffic changes roll out of the seven-day window.
    function test_normal_Hormuz() public {
        _normal(_hormuz());
    }

    /// @notice Visible traffic falls and recovers over five days, exercising liquidation and backstop.
    function test_stressAndRecovery_Hormuz() public {
        _stressAndRecovery(_hormuz());
    }

    /// @notice Supplied live, PortWatch-filled and live observations permit settlement and exits.
    function test_fallbackObservationsAndRecovery_Hormuz() public {
        MarketConfig memory config = _hormuz();
        MarketState memory expected = _configure(config);
        ScenarioState memory positions = _openPositions(config, ScenarioConfig(20e6, 10e6, 10e6), expected);
        uint16[7] memory ships = _hormuzWeek();
        // The oracle boundary supplies a live block, a PortWatch-filled outage block, then another live block.
        _observe(Observation(_rollShips(ships, 0, 72), 1 days));
        _assertObservation(Q96 * 492 / 7, vm.getBlockTimestamp());
        _observe(Observation(_rollShips(ships, 1, 69), 1 days));
        _assertObservation(Q96 * 491 / 7, vm.getBlockTimestamp());
        _depositTaker(users.taker1, positions.longId, TAKER_1_MARGIN);
        expected.custody += TAKER_1_MARGIN;
        assertTrue(assertTakerSettled(market, positions.longId).meetsInitialMargin, "fallback permits settlement");
        _assertMarketState(expected);
        _observe(Observation(_rollShips(ships, 2, 68), 1 days));
        _assertObservation(Q96 * 489 / 7, vm.getBlockTimestamp());
        _assertHealthy(positions);
        _exitPositions(positions, users.taker1, expected);
    }

    /// @notice Modest changes in trailing 24-hour revenue allow maker moves, reductions and exits.
    function test_normal_PumpRevenue() public {
        _normal(_pumpRevenue());
    }

    /// @notice Falling 24-hour revenue triggers liquidation and backstop before recovery.
    function test_stressAndRecovery_PumpRevenue() public {
        _stressAndRecovery(_pumpRevenue());
    }

    /// @notice A corrected revenue total reprices open longs and shorts before settlement and exit.
    function test_revenueCorrection_PumpRevenue() public {
        MarketConfig memory config = _pumpRevenue();
        MarketState memory expected = _configure(config);
        ScenarioState memory positions = _openPositions(config, ScenarioConfig(20e6, 10e6, 10e6), expected);

        _observe(_revenueObservation(800_000, 1 hours));
        _assertObservation(8 * Q96, vm.getBlockTimestamp());
        PositionPreview memory longBefore = market.previewPosition(positions.longId);
        PositionPreview memory shortBefore = market.previewPosition(positions.shortId);

        // A backfill revises the reported total and arrives as a fresh publication.
        _observe(_revenueObservation(780_000, 15 minutes));
        _assertObservation(Q96 * 78 / 10, vm.getBlockTimestamp());
        PositionPreview memory longAfter = market.previewPosition(positions.longId);
        PositionPreview memory shortAfter = market.previewPosition(positions.shortId);
        assertLt(longAfter.markPrice, longBefore.markPrice, "downward correction lowers the mark");
        assertLt(longAfter.unrealizedPnl, longBefore.unrealizedPnl, "long loses value on correction");
        assertGt(shortAfter.unrealizedPnl, shortBefore.unrealizedPnl, "short gains value on correction");
        _assertMarketState(expected);

        _depositTaker(users.taker1, positions.longId, 0);
        _depositTaker(users.taker2, positions.shortId, 0);
        _assertHealthy(positions);
        _observe(Observation(config.index, 6 hours));
        _exitPositions(positions, users.taker1, expected);
    }

    /// @notice Modest revenue growth raises the log index before the extra income leaves the 24-hour window.
    function test_normal_Elysium() public {
        _normal(_elysium());
    }

    /// @notice Revenue halves, quarters and falls to an eighth, then recovers after liquidation and rescue.
    function test_stressAndRecovery_Elysium() public {
        _stressAndRecovery(_elysium());
    }

    /// @notice Last-published data remains usable through latency, expires, then permits retry after publication.
    function test_frozenObservationAndRecovery_Elysium() public {
        MarketConfig memory config = _elysium();
        MarketState memory expected = _configure(config);
        ScenarioState memory positions = _openPositions(config, ScenarioConfig(20e6, 10e6, 10e6), expected);
        uint256 publishedAt = vm.getBlockTimestamp();

        // A missed five-minute publication retains the value and timestamp of the last successful observation.
        vm.warp(publishedAt + 5 minutes);
        market.touch();
        _assertObservation(config.index, publishedAt);
        vm.warp(publishedAt + market.latency());
        _depositTaker(users.taker1, positions.longId, TAKER_1_MARGIN);
        expected.custody += TAKER_1_MARGIN;
        _assertObservation(config.index, publishedAt);
        _assertMarketState(expected);

        vm.warp(vm.getBlockTimestamp() + 1);
        Position memory beforeState = market.positions(positions.longId);
        uint256 walletBefore = forkUsdcBalance(users.taker1);
        AdjustTakerParams memory params = takerMarginParams(positions.longId, int128(TAKER_1_MARGIN));
        params.deadline = forkDeadline();
        vm.expectRevert(Errors.StaleBeaconIndex.selector);
        vm.prank(users.taker1);
        market.adjustTaker(params);
        assertEq(market.positions(positions.longId), beforeState, "stale observation leaves position unchanged");
        assertEq(forkUsdcBalance(users.taker1), walletBefore, "stale adjustment takes no collateral");
        _assertObservation(config.index, publishedAt);
        _assertMarketState(expected);

        // Resume publication on the next five-minute boundary and retry the same adjustment.
        _observe(Observation(config.index, 5 minutes - 1));
        PositionPreview memory resumed = market.previewPosition(positions.longId);
        vm.prank(users.taker1);
        market.adjustTaker(params);
        assertEq(forkUsdcBalance(users.taker1), walletBefore - TAKER_1_MARGIN, "retry collects collateral once");
        assertEq(
            int256(uint256(market.positions(positions.longId).margin)),
            resumed.settledMargin + int256(uint256(TAKER_1_MARGIN)),
            "retry credits settled margin"
        );
        expected.custody += TAKER_1_MARGIN;
        assertTrue(assertTakerSettled(market, positions.longId).meetsInitialMargin, "fresh data restores operation");
        _assertObservation(config.index, vm.getBlockTimestamp());
        _assertMarketState(expected);
        _exitPositions(positions, users.taker1, expected);
    }

    /// @notice A sustained positive EMA spread makes longs pay and shorts receive funding upon settlement.
    function test_positiveFunding_Elysium() public {
        _fundingDirection(true);
    }

    /// @notice A sustained negative EMA spread makes shorts pay and longs receive funding upon settlement.
    function test_negativeFunding_Elysium() public {
        _fundingDirection(false);
    }

    /// @notice High index values retain consistent sizing, accrual, maker moves and exits under low volume.
    function test_normal_InternetMeltdown() public {
        _normal(_internetMeltdown());
    }

    /// @notice High index values support liquidation, backstop and recovery under a directional trading burst.
    function test_stressAndRecovery_InternetMeltdown() public {
        _stressAndRecovery(_internetMeltdown());
    }

    function _hormuz() private pure returns (MarketConfig memory config) {
        // Illustrative pre-disruption traffic: seven blocks with 70 distinct visible ships each.
        uint16[7] memory ships = _hormuzWeek();
        config = _marketConfig(70 * Q96, 4000e6, 420);
        config.normal = new Observation[](4);
        config.normal[0] = Observation(_rollShips(ships, 0, 72), 1 days);
        config.normal[1] = Observation(_rollShips(ships, 1, 68), 1 days);
        // Days 3-7 repeat 70; the two changed blocks expire on days 8 and 9.
        config.normal[2] = Observation(_rollShips(ships, 0, 70), 6 days);
        config.normal[3] = Observation(_rollShips(ships, 1, 70), 1 days);
        ships = _hormuzWeek();
        config.stress = new Observation[](5);
        config.stress[0] = Observation(_rollShips(ships, 0, 56), 1 days);
        config.stress[1] = Observation(_rollShips(ships, 1, 42), 1 days);
        // Zero AIS-visible ships in one block leaves six other blocks in the average.
        config.stress[2] = Observation(_rollShips(ships, 2, 0), 1 days);
        config.stress[3] = Observation(_rollShips(ships, 3, 126), 1 days);
        config.stress[4] = Observation(_rollShips(ships, 4, 126), 1 days);
        // Collateral covers two days of funding and utilization before the liquidation checkpoint.
        config.stressMargin = 13e6;
        config.rescueMargin = 50e6;
    }

    /// @dev Builds published fixture values from already-filtered daily counts at the oracle boundary.
    function _rollShips(uint16[7] memory ships, uint256 expiredDay, uint16 incoming) private pure returns (uint256) {
        ships[expiredDay] = incoming;
        uint256 total;
        for (uint256 i; i < ships.length; ++i) {
            total += ships[i];
        }
        return total * Q96 / 7;
    }

    function _hormuzWeek() private pure returns (uint16[7] memory) {
        return [uint16(70), 70, 70, 70, 70, 70, 70];
    }

    function _pumpRevenue() private pure returns (MarketConfig memory config) {
        Observation memory baseline = _revenueObservation(794_000, 0);
        config = _marketConfig(baseline.index, 5000e6, 600);
        config.normal = new Observation[](3);
        config.normal[0] = _revenueObservation(798_000, 6 hours);
        config.normal[1] = _revenueObservation(803_000, 6 hours);
        config.normal[2] = Observation(baseline.index, 12 hours);
        config.stress = new Observation[](5);
        config.stress[0] = _revenueObservation(770_000, 6 hours);
        config.stress[1] = _revenueObservation(730_000, 6 hours);
        config.stress[2] = _revenueObservation(690_000, 1 hours);
        config.stress[3] = _revenueObservation(755_000, 6 hours);
        config.stress[4] = Observation(baseline.index, 12 hours);
        config.stressMargin = 7.75e6;
    }

    /// @dev Scales supplied DefiLlama dailyRevenue totals for the launchpad into $100k index units.
    function _revenueObservation(uint256 revenueUsd, uint32 elapsed) private pure returns (Observation memory) {
        return Observation(revenueUsd * Q96 / 100_000, elapsed);
    }

    function _elysium() private pure returns (MarketConfig memory config) {
        config = _marketConfig(Q96 * 2197 / 100, 10_000e6, 420);
        // log2(micro-HYPE/hour): +0.14 points is approximately 10% revenue growth.
        config.normal = new Observation[](3);
        config.normal[0] = Observation(config.index + Q96 * 7 / 100, 5 minutes);
        config.normal[1] = Observation(config.index + Q96 * 14 / 100, 5 minutes);
        config.normal[2] = Observation(config.index, 24 hours);
        // Sample a severe rolling-window contraction and recovery at five-minute-aligned checkpoints.
        // -1, -2 and -3 points mean half, quarter and eighth of the initial average revenue.
        config.stress = new Observation[](5);
        config.stress[0] = Observation(config.index - Q96, 12 hours);
        config.stress[1] = Observation(config.index - Q96 * 2, 12 hours);
        config.stress[2] = Observation(config.index - Q96 * 3, 12 hours);
        config.stress[3] = Observation(config.index - Q96, 12 hours);
        config.stress[4] = Observation(config.index, 24 hours);
        // Five-times starting leverage leaves room for a full day's funding and utilization before liquidation.
        config.stressMargin = 10e6;
    }

    function _internetMeltdown() private pure returns (MarketConfig memory) {
        return _marketConfig(Q96 * 49_907 / 100, 20_000e6, 300);
    }

    function _marketConfig(
        uint256 index,
        uint128 seedMargin,
        int24 rangeHalfWidth
    )
        private
        pure
        returns (MarketConfig memory config)
    {
        config.index = index;
        config.seedMargin = seedMargin;
        config.rangeHalfWidth = rangeHalfWidth;
        config.stressMargin = RISK_TAKER_MARGIN;
        config.rescueMargin = TAKER_1_MARGIN;
        config.normal = new Observation[](2);
        config.normal[0] = Observation(index * 1005 / 1000, 1 hours);
        config.normal[1] = Observation(index, 1 hours);
        config.stress = new Observation[](4);
        config.stress[0] = Observation(index * 92 / 100, 1 hours);
        config.stress[1] = Observation(index * 88 / 100, 15 minutes);
        config.stress[2] = Observation(index * 95 / 100, 30 minutes);
        config.stress[3] = Observation(index, 2 hours);
    }

    function _normal(MarketConfig memory config) private {
        ScenarioConfig memory scenario = ScenarioConfig(20e6, 10e6, 10e6);
        MarketState memory expected = _configure(config);
        ScenarioState memory positions = _openPositions(config, scenario, expected);
        assertLt(positions.openingVolume, 40e6, "normal has low traded notional");
        _assertHealthy(positions);

        for (uint256 i; i < config.normal.length - 1; ++i) {
            _observe(config.normal[i]);
        }
        assertGt(market.previewPosition(positions.makerId).pendingLpFees, 0, "maker earns trading fees");
        assertGt(market.previewPosition(positions.longId).pendingUtil, 0, "long accrues utilization fees");
        _moveMaker(positions.makerId, config.rangeHalfWidth, expected);

        adjustForkTaker(users.taker1, positions.longId, 0, -int256(uint256(positions.longAmount / 2)), true);
        expected.openInterest.long -= positions.longAmount / 2;
        assertEq(market.positions(positions.longId).delta.amount0(), int256(uint256(expected.openInterest.long)));
        assertEq(market.positionOwner(positions.longId), users.taker1, "reduction preserves long ownership");
        assertTrue(assertTakerSettled(market, positions.longId).meetsInitialMargin, "reduced long remains healthy");
        _reduceMaker(positions, expected);
        _assertMarketState(expected);
        _assertHealthy(positions);

        _observe(config.normal[config.normal.length - 1]);
        _exitPositions(positions, users.taker1, expected);
    }

    function _stressAndRecovery(MarketConfig memory config) private {
        // Higher one-sided volume, with two separately owned longs exposed to the same decline.
        ScenarioConfig memory scenario = ScenarioConfig(50e6, 20e6, config.stressMargin);
        MarketState memory expected = _configure(config);
        ScenarioState memory positions = _openPositions(config, scenario, expected);
        uint256 rescueId = _openTaker(users.backstopper, scenario.takerMargin, int256(uint256(positions.longAmount)));
        positions.openingVolume += int256(market.positions(rescueId).delta.amount1()).abs();
        assertGt(positions.openingVolume, 100e6, "stress has higher traded notional");
        expected.custody += scenario.takerMargin;
        expected.openInterest.long += positions.longAmount;
        _assertMarketState(expected);

        for (uint256 i; i < config.stress.length - 3; ++i) {
            _observe(config.stress[i]);
        }
        _moveMaker(positions.makerId, config.rangeHalfWidth, expected);
        _reduceMaker(positions, expected);
        _liquidateLong(positions.longId, expected);

        _observe(config.stress[config.stress.length - 3]);
        _backstopLong(rescueId, config.rescueMargin, expected);
        positions.longId = rescueId;
        assertTrue(market.previewPosition(positions.shortId).meetsInitialMargin, "short survives the decline");

        _observe(config.stress[config.stress.length - 2]);
        assertNotEq(market.cumulatives().fundingX96, 0, "pool/index divergence accrues funding");
        assertFalse(market.previewPosition(rescueId).liquidatable, "rescued long survives partial recovery");
        _observe(config.stress[config.stress.length - 1]);
        _exitPositions(positions, users.positionRecipient, expected);
    }

    function _configure(MarketConfig memory config) private returns (MarketState memory expected) {
        modules.beacon = new ConfigurableBeacon(config.index, vm.getBlockTimestamp());
        market = createPerp(modules, openWithdrawalConfig(), ARBITRUM_POOL_MANAGER, ARBITRUM_USDC, STROBE_SAFE);
        controller = IWithdrawalController(market.withdrawalController());
        labelContracts(market, ARBITRUM_POOL_MANAGER, ARBITRUM_USDC);
        _assertMarketState(expected);
        expected.seedId = _openMaker(users.maker2, config.seedMargin, config.seedMargin / 2, config.rangeHalfWidth * 5);
        expected.makerLiquidity = market.makerDetails(expected.seedId).liquidity;
        expected.custody = config.seedMargin;
        _assertMarketState(expected);
    }

    /// @dev Supplies successful published observations, including their original timestamps, at the oracle boundary.
    function _observe(Observation memory observation) private {
        vm.warp(vm.getBlockTimestamp() + observation.elapsed);
        ConfigurableBeacon(address(modules.beacon)).set(observation.index, vm.getBlockTimestamp());
        market.touch();
        _assertObservation(observation.index, vm.getBlockTimestamp());
        assertEq(market.rates().lastTouch, vm.getBlockTimestamp(), "observation updates accrual checkpoint");
    }

    function _assertObservation(uint256 expectedIndex, uint256 expectedUpdatedAt) private view {
        (uint256 actualIndex, uint256 actualUpdatedAt) = modules.beacon.index();
        assertEq(actualIndex, expectedIndex, "published index");
        assertEq(actualUpdatedAt, expectedUpdatedAt, "publication timestamp");
    }

    function _fundingDirection(bool positive) private {
        MarketConfig memory config = _elysium();
        MarketState memory expected = _configure(config);
        ScenarioState memory positions = _openPositions(config, ScenarioConfig(20e6, 10e6, 10e6), expected);
        uint256 targetIndex = positive ? config.index - Q96 * 14 / 100 : config.index + Q96 * 14 / 100;
        // Repeated publications sustain the spread long enough for the ten-minute EMAs and funding to respond.
        _observe(Observation(targetIndex, 5 minutes));
        _observe(Observation(targetIndex, 5 minutes));
        int256 cumulativeBefore = market.cumulatives().fundingX96;
        _observe(Observation(targetIndex, 5 minutes));

        int256 direction = positive ? int256(1) : -int256(1);
        assertGt(int256(market.rates().fundingPerDay) * direction, 0, "funding follows the sustained EMA spread");
        assertGt((market.cumulatives().fundingX96 - cumulativeBefore) * direction, 0, "funding accrues with its rate");
        assertGt(market.previewPosition(positions.longId).pendingFunding * direction, 0, "long funding direction");
        assertLt(market.previewPosition(positions.shortId).pendingFunding * direction, 0, "short funding direction");
        _depositTaker(users.taker1, positions.longId, 0);
        _depositTaker(users.taker2, positions.shortId, 0);
        _assertMarketState(expected);
    }

    function _openPositions(
        MarketConfig memory config,
        ScenarioConfig memory scenario,
        MarketState memory expected
    )
        private
        returns (ScenarioState memory positions)
    {
        positions.makerId = _openMaker(users.maker1, 200e6, 100e6, config.rangeHalfWidth);
        positions.makerLiquidity = market.makerDetails(positions.makerId).liquidity;
        positions.longAmount = uint128(uint256(scenario.longNotional).fullMulDiv(Q96, config.index));
        positions.shortAmount = uint128(uint256(scenario.shortNotional).fullMulDiv(Q96, config.index));
        positions.longId = _openTaker(users.taker1, scenario.takerMargin, int256(uint256(positions.longAmount)));
        positions.shortId = _openTaker(users.taker2, TAKER_1_MARGIN, -int256(uint256(positions.shortAmount)));
        positions.openingVolume = int256(market.positions(positions.longId).delta.amount1()).abs()
            + int256(market.positions(positions.shortId).delta.amount1()).abs();
        expected.makerLiquidity += positions.makerLiquidity;
        expected.custody += 200e6 + scenario.takerMargin + TAKER_1_MARGIN;
        expected.openInterest = OpenInterest(positions.longAmount, positions.shortAmount);
        _assertMarketState(expected);
    }

    function _openMaker(
        address holder,
        uint128 margin,
        uint128 inventoryBudget,
        int24 halfWidth
    )
        private
        returns (uint256)
    {
        (int24 tick, uint160 sqrtPrice, uint256 price,) = market.poolState();
        // Floor to a usable tick even for markets whose index is below one.
        int24 center = tick / TICK_SPACING * TICK_SPACING;
        if (center > tick) center -= TICK_SPACING;
        OpenMakerParams memory params = makerParams(holder, margin, center - halfWidth, center + halfWidth, 0);
        uint256 amount0 = uint256(inventoryBudget / 2).fullMulDiv(Q96, price);
        params.liquidity = LiquidityAmounts.getLiquidityForAmounts(
            sqrtPrice,
            TickMath.getSqrtPriceAtTick(params.tickLower),
            TickMath.getSqrtPriceAtTick(params.tickUpper),
            amount0,
            inventoryBudget / 2
        );
        params.deadline = forkDeadline();
        return _openAndAssertMaker(params);
    }

    function _openAndAssertMaker(OpenMakerParams memory params) private returns (uint256 posId) {
        uint256 expectedId = market.nextPosId();
        uint256 walletBefore = forkUsdcBalance(params.holder);
        vm.expectEmit(address(market));
        emit IPerp.PositionOwnerUpdated(expectedId, address(0), params.holder);
        posId = openMaker(market, params);
        Maker memory actual = market.makerDetails(posId);
        assertEq(posId, expectedId, "maker position ID");
        assertEq(market.positionOwner(posId), params.holder, "maker owner");
        assertEq(actual.tickLower, params.tickLower, "opening lower tick");
        assertEq(actual.tickUpper, params.tickUpper, "opening upper tick");
        assertEq(actual.liquidity, params.liquidity, "opening maker liquidity");
        assertEq(market.positions(posId).margin, params.margin, "opening maker margin");
        assertEq(forkUsdcBalance(params.holder), walletBefore - params.margin, "maker funds collateral");
        assertTrue(assertMakerSettled(market, posId).meetsInitialMargin, "opening maker health");
    }

    function _openTaker(address holder, uint128 margin, int256 amount) private returns (uint256 posId) {
        uint256 expectedId = market.nextPosId();
        uint256 walletBefore = forkUsdcBalance(holder);
        vm.expectEmit(address(market));
        emit IPerp.PositionOwnerUpdated(expectedId, address(0), holder);
        posId = openForkTaker(holder, margin, amount);
        assertEq(posId, expectedId, "taker position ID");
        assertEq(market.positionOwner(posId), holder, "taker owner");
        assertEq(market.positions(posId).delta.amount0(), amount, "opening taker exposure");
        assertEq(forkUsdcBalance(holder), walletBefore - margin, "taker funds collateral");
        assertTrue(assertTakerSettled(market, posId).meetsInitialMargin, "opening taker health");
    }

    function _depositTaker(address holder, uint256 posId, uint128 marginIn) private {
        Position memory expected = market.positions(posId);
        PositionPreview memory preview = market.previewPosition(posId);
        uint256 walletBefore = forkUsdcBalance(holder);
        expected.margin = uint128(uint256(preview.settledMargin + int256(uint256(marginIn))));
        adjustForkTaker(holder, posId, int128(marginIn), 0, false);
        expected.lastCumlFundingX96 = market.cumulatives().fundingX96;
        assertEq(market.positions(posId), expected);
        assertEq(market.positionOwner(posId), holder, "settlement preserves owner");
        assertEq(forkUsdcBalance(holder), walletBefore - marginIn, "settlement collateral transfer");
        assertTakerSettled(market, posId);
    }

    function _moveMaker(uint256 posId, int24 halfWidth, MarketState memory expected) private {
        MoveState memory beforeState = MoveState({
            maker: market.makerDetails(posId),
            nextPosId: market.nextPosId(),
            wallet: forkUsdcBalance(users.maker1),
            preview: market.previewPosition(posId)
        });
        MoveMakerParams memory params = moveMakerParams(
            posId,
            beforeState.maker.tickLower - halfWidth,
            beforeState.maker.tickUpper + halfWidth,
            beforeState.maker.liquidity,
            int128(MAKER_1_MARGIN * 5)
        );
        params.deadline = forkDeadline();
        vm.expectEmit(address(market));
        emit IPerp.MakerMoved(
            posId,
            users.maker1,
            beforeState.maker.tickLower,
            beforeState.maker.tickUpper,
            params.tickLower,
            params.tickUpper,
            beforeState.maker.liquidity,
            params.liquidity,
            params.marginDelta,
            beforeState.preview.pendingFunding,
            beforeState.preview.pendingLpFees
        );
        vm.prank(users.maker1);
        market.moveMaker(params);
        Maker memory actual = market.makerDetails(posId);
        assertEq(actual.tickLower, params.tickLower, "moved lower tick");
        assertEq(actual.tickUpper, params.tickUpper, "moved upper tick");
        assertEq(actual.liquidity, params.liquidity, "moved liquidity");
        assertEq(market.positionOwner(posId), users.maker1, "move preserves ownership");
        assertEq(market.nextPosId(), beforeState.nextPosId, "move preserves position ID");
        uint256 deposit = uint128(params.marginDelta);
        assertEq(forkUsdcBalance(users.maker1), beforeState.wallet - deposit, "move collects deposit");
        assertEq(
            int256(uint256(market.positions(posId).margin)), beforeState.preview.settledMargin + params.marginDelta
        );
        assertTrue(assertMakerSettled(market, posId).meetsInitialMargin, "moved maker remains healthy");
        expected.custody += deposit;
        _assertMarketState(expected);
    }

    function _reduceMaker(ScenarioState memory positions, MarketState memory expected) private {
        PositionPreview memory beforeState = market.previewPosition(positions.makerId);
        uint256 walletBefore = forkUsdcBalance(users.maker1);
        uint128 liquidityOut = positions.makerLiquidity / 4;
        adjustForkMaker(users.maker1, positions.makerId, 0, -int128(liquidityOut));
        positions.makerLiquidity -= liquidityOut;
        expected.makerLiquidity -= liquidityOut;
        assertEq(
            market.makerDetails(positions.makerId).liquidity, positions.makerLiquidity, "remaining maker liquidity"
        );
        assertEq(market.positionOwner(positions.makerId), users.maker1, "reduction preserves maker ownership");
        assertEq(forkUsdcBalance(users.maker1), walletBefore, "liquidity reduction retains collateral");
        assertEq(int256(uint256(market.positions(positions.makerId).margin)), beforeState.settledMargin);
        assertTrue(assertMakerSettled(market, positions.makerId).meetsInitialMargin, "reduced maker remains healthy");
        _assertMarketState(expected);
    }

    function _liquidateLong(uint256 posId, MarketState memory expected) private {
        PositionPreview memory distressed = market.previewPosition(posId);
        assertTrue(distressed.liquidatable, "decline makes long liquidatable");
        assertFalse(distressed.backstoppable, "first decline stays above backstop threshold");
        uint128 amount = fullTakerAmount(market, posId);
        uint256 holderBefore = forkUsdcBalance(users.taker1);
        uint256 keeperBefore = forkUsdcBalance(users.liquidationFeeRecipient);
        vm.expectEmit(address(market));
        emit IPerp.TakerLiquidated(posId, users.liquidationFeeRecipient, amount, distressed.nominalLiqFee);
        vm.expectEmit(address(market));
        emit IPerp.PositionOwnerUpdated(posId, users.taker1, address(0));
        vm.prank(users.liquidator);
        market.liquidateTaker(posId, users.liquidationFeeRecipient, amount);
        uint256 reward = forkUsdcBalance(users.liquidationFeeRecipient) - keeperBefore;
        assertGt(distressed.nominalLiqFee, 0, "liquidation has a nominal fee");
        assertEq(reward, distressed.nominalLiqFee, "keeper receives the full nominal reward");
        _assertClosed(posId);
        expected.openInterest.long -= amount;
        expected.custody -= reward + (forkUsdcBalance(users.taker1) - holderBefore);
        _assertMarketState(expected);
    }

    function _backstopLong(uint256 posId, uint128 marginIn, MarketState memory expected) private {
        PositionPreview memory distressed = market.previewPosition(posId);
        Position memory positionBefore = market.positions(posId);
        uint256 walletBefore = forkUsdcBalance(users.backstopper);
        assertTrue(distressed.backstoppable, "deeper decline enables backstop");
        uint128 expectedMargin = uint128(uint256(distressed.settledMargin + int256(uint256(marginIn))));
        uint64 deadline = forkDeadline();
        vm.expectEmit(address(market));
        emit IPerp.TakerBackstopped(
            posId,
            marginIn,
            users.positionRecipient,
            distressed.pendingFunding,
            distressed.pendingUtil,
            positionBefore.delta,
            expectedMargin,
            market.cumulatives().fundingX96
        );
        vm.expectEmit(address(market));
        emit IPerp.PositionOwnerUpdated(posId, users.backstopper, users.positionRecipient);
        vm.prank(users.backstopper);
        market.backstopTaker(posId, marginIn, users.positionRecipient, deadline);
        assertEq(market.positionOwner(posId), users.positionRecipient, "rescue transfers ownership");
        assertEq(market.positions(posId).delta, positionBefore.delta, "rescue preserves exposure");
        assertEq(forkUsdcBalance(users.backstopper), walletBefore - marginIn, "rescuer funds collateral");
        assertEq(market.positions(posId).margin, expectedMargin, "rescue credits settled margin");
        assertFalse(assertTakerSettled(market, posId).liquidatable, "rescue restores health");
        expected.custody += marginIn;
        _assertMarketState(expected);
    }

    function _exitPositions(ScenarioState memory positions, address longHolder, MarketState memory expected) private {
        expected.custody -= _closeTaker(longHolder, positions.longId);
        expected.openInterest.long = 0;
        _assertMarketState(expected);
        expected.custody -= _closeTaker(users.taker2, positions.shortId);
        expected.openInterest.short = 0;
        _assertMarketState(expected);
        uint256 walletBefore = forkUsdcBalance(users.maker1);
        adjustForkMaker(users.maker1, positions.makerId, 0, -int128(positions.makerLiquidity));
        // A maker can convert to a taker holding the residual from its traded range.
        if (market.positionOwner(positions.makerId) != address(0)) _closeTaker(users.maker1, positions.makerId);
        _assertClosed(positions.makerId);
        uint256 payout = forkUsdcBalance(users.maker1) - walletBefore;
        assertGt(payout, 0, "maker recovers collateral");
        expected.custody -= payout;
        expected.makerLiquidity -= positions.makerLiquidity;
        _assertMarketState(expected);
        assertEq(market.positionOwner(expected.seedId), users.maker2, "seed maker remains active");
        assertEq(market.makerDetails(expected.seedId).liquidity, expected.makerLiquidity, "only seed liquidity remains");
    }

    function _closeTaker(address holder, uint256 posId) private returns (uint256 payout) {
        uint256 walletBefore = forkUsdcBalance(holder);
        int256 size = market.positions(posId).delta.amount0();
        vm.expectEmit(address(market));
        emit IPerp.PositionOwnerUpdated(posId, holder, address(0));
        adjustForkTaker(holder, posId, 0, -size, true);
        _assertClosed(posId);
        payout = forkUsdcBalance(holder) - walletBefore;
        assertGt(payout, 0, "taker recovers collateral");
    }

    function _assertHealthy(ScenarioState memory positions) private view {
        assertTrue(market.previewPosition(positions.makerId).meetsInitialMargin, "normal maker is healthy");
        assertTrue(market.previewPosition(positions.longId).meetsInitialMargin, "normal long is healthy");
        assertTrue(market.previewPosition(positions.shortId).meetsInitialMargin, "normal short is healthy");
    }

    function _assertClosed(uint256 posId) private view {
        Position memory expectedPosition;
        Maker memory expectedMaker;
        Taker memory expectedTaker;
        assertEq(market.positionOwner(posId), address(0), "position has exited");
        assertEq(market.positions(posId), expectedPosition);
        assertEq(market.makerDetails(posId), expectedMaker);
        assertEq(market.takerDetails(posId), expectedTaker);
    }

    function _assertMarketState(MarketState memory expected) private view {
        assertEq(market.fundingState().makerLiquidity, expected.makerLiquidity, "total maker liquidity");
        assertEq(market.openInterest(), expected.openInterest);
        assertForkCustody(forkUsdcBalance(address(market)), expected.custody);
        assertEq(market.solvencyState().badDebt, 0, "market has no bad debt");
    }
}
