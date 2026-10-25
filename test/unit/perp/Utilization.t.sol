// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { SafeTransferLib } from "solady/src/utils/SafeTransferLib.sol";
import { IPerp } from "src/interfaces/IPerp.sol";
import { IPriceImpact } from "src/interfaces/modules/IPriceImpact.sol";
import {
    E6,
    MAX_INDEX_X96,
    MAX_SQRT_PRICE_X96,
    MIN_INDEX_X96,
    MIN_SQRT_PRICE_X96,
    ONE_DAY,
    Q96,
    TICK_SPACING,
    USDC,
    WAD
} from "src/libraries/Constants.sol";
import {
    Capacity,
    Cumulatives,
    OpenInterest,
    Position,
    PositionPreview,
    PricePair,
    Rates,
    SwapResult,
    UtilizationBand
} from "src/libraries/Structs.sol";
import { Fees } from "src/modules/Fees.sol";
import { PriceImpact } from "src/modules/PriceImpact.sol";

import { PerpMock } from "../../mocks/PerpMock.sol";
import { TakerActionExpected } from "../../utils/TakerActionExpected.sol";
import { UtilizationPerpBase } from "../../utils/UtilizationPerpBase.sol";
import { UtilizationReference } from "../../utils/UtilizationReference.sol";

/// @dev All maker/taker actions, touch and accrual-capable setters refresh strict-band utilization capacity.
/// This suite owns allocation, traversal and capacity behavior; entry-point suites assert their own changes. It runs on
/// the utilization market, which charges only utilization fees, with maker 1 open.
contract UtilizationTest is UtilizationPerpBase {
    using FixedPointMathLib for uint256;
    using SafeTransferLib for address;

    /// @dev A quarter of the default taker size.
    int256 internal constant SMALL_DELTA = 0.1e6;
    /// @dev Liquidity of the narrow ranges that probe reward allocation.
    uint128 internal constant RANGE_LIQUIDITY = 10_000_000;

    // narrow ranges wholly below the initial price, wholly above it, and just below it
    int24 internal constant LOW_TICK_LOWER = 38_820;
    int24 internal constant LOW_TICK_UPPER = 38_970;
    int24 internal constant HIGH_TICK_LOWER = 39_300;
    int24 internal constant HIGH_TICK_UPPER = 39_450;
    int24 internal constant NEAR_TICK_LOWER = 39_000;
    int24 internal constant NEAR_TICK_UPPER = 39_090;

    function setUp() public override {
        super.setUp();
        Fees utilizationFees =
            new Fees(users.owner, 0, 0, Fees.LpFeeConfig(0, 0, 1, 0, uint24(E6)), TARGET_UTILIZATION, WAD, WAD, 0);
        vm.label(address(utilizationFees), "utilizationFees");
        createUtilizationPerp(utilizationFees);
        openMaker1();
    }

    // Happy paths

    function test_touch_CapacityUsesStrictBandAndClosingDirection() public {
        // A symmetric band cannot end exactly at the AMM price, so each band reaches a hair past it.
        (,, uint256 amm,) = perp.poolState();
        _setBand(_price(39_000), amm + amm / 1e6);
        (uint256 lower, uint256 upper) = band.sqrtPriceBounds(0, 0, 0, 0, perp.rates().lastMark);
        assertEq(perp.utilizationBand().lower, lower);
        assertEq(perp.utilizationBand().upper, upper);
        Capacity memory expected = makerCapacity(perp, perp.makerDetails(posIds.maker1));
        assertEq(perp.capacity().long, expected.long);
        assertEq(perp.capacity().short, expected.short);
        assertGt(perp.capacity().long, 1000 * perp.capacity().short);

        _setBand(amm - amm / 1e6, _price(39_240));
        expected = makerCapacity(perp, perp.makerDetails(posIds.maker1));
        assertEq(perp.capacity().long, expected.long);
        assertEq(perp.capacity().short, expected.short);
        assertGt(perp.capacity().short, 1000 * perp.capacity().long);
    }

    function test_refresh_CacheMatchesIndependentCapacityAcrossPoolAndBandChanges() public {
        openTaker1();
        openTaker2();
        bytes memory pool = _poolState();
        UtilizationBand memory bounds = perp.utilizationBand();
        Capacity memory before = perp.capacity();
        _adjustMaker(posIds.maker1, 0);
        assertEq(_poolState(), pool, "margin-only refresh leaves the pool unchanged");
        assertEq(abi.encode(perp.utilizationBand()), abi.encode(bounds));
        _assertCachedCapacityAndNextInterval();

        vm.prank(users.taker1);
        perp.adjustTaker(adjustTakerParams(posIds.taker1, 0, SMALL_DELTA));
        assertNotEq(_poolState(), pool, "swap changes pool geometry");
        assertEq(abi.encode(perp.utilizationBand()), abi.encode(bounds), "fixed mark keeps identical band endpoints");
        assertNotEq(abi.encode(perp.capacity()), abi.encode(before), "same-band pool mutation must rebuild capacity");
        _assertCachedCapacityAndNextInterval();

        pool = _poolState();
        before = perp.capacity();
        vm.prank(users.owner);
        band.setPriceImpactBound(0.01e18);
        _adjustMaker(posIds.maker1, 0);
        assertEq(_poolState(), pool, "band replacement leaves pool geometry unchanged");
        assertNotEq(abi.encode(perp.utilizationBand()), abi.encode(bounds));
        assertNotEq(abi.encode(perp.capacity()), abi.encode(before), "changed band must invalidate cached capacity");
        _assertCachedCapacityAndNextInterval();
    }

    function test_previewPosition_RewardsLongClosingLiquidityOnly() public {
        uint256 below =
            openMaker(makerParams(users.maker1, MAKER_1_MARGIN, LOW_TICK_LOWER, LOW_TICK_UPPER, RANGE_LIQUIDITY));
        uint256 above =
            openMaker(makerParams(users.maker1, MAKER_1_MARGIN, HIGH_TICK_LOWER, HIGH_TICK_UPPER, RANGE_LIQUIDITY));
        uint256 taker = openTaker(takerParams(users.taker1, TAKER_1_MARGIN, SMALL_DELTA));
        skip(1 hours);
        assertGt(perp.previewPosition(below).pendingLpFees, 0);
        assertEq(perp.previewPosition(above).pendingLpFees, 0);
        assertGt(perp.previewPosition(taker).pendingUtil, 0);
        _assertPreviewAndVirtualState(below);
    }

    function test_previewPosition_RewardsShortClosingLiquidityOnly() public {
        uint256 below =
            openMaker(makerParams(users.maker1, MAKER_1_MARGIN, LOW_TICK_LOWER, LOW_TICK_UPPER, RANGE_LIQUIDITY));
        uint256 above =
            openMaker(makerParams(users.maker1, MAKER_1_MARGIN, HIGH_TICK_LOWER, HIGH_TICK_UPPER, RANGE_LIQUIDITY));
        openTaker(takerParams(users.taker2, TAKER_2_MARGIN, -SMALL_DELTA));
        skip(1 hours);
        assertEq(perp.previewPosition(below).pendingLpFees, 0);
        assertGt(perp.previewPosition(above).pendingLpFees, 0);
        _assertPreviewAndVirtualState(above);
    }

    function test_touch_BandChangePreservesOldPeriodAndExcludesFutureRewards() public {
        openTaker1();
        skip(1 hours);
        uint256 earned = perp.previewPosition(posIds.maker1).pendingLpFees;
        assertGt(earned, 0);
        _outsideBand();
        assertEq(perp.previewPosition(posIds.maker1).pendingLpFees, earned);
        skip(1 hours);
        assertEq(perp.previewPosition(posIds.maker1).pendingLpFees, earned);
        assertGt(perp.previewPosition(posIds.taker1).pendingReserveUtil, 0);
        _assertPreviewAndVirtualState(posIds.maker1);
    }

    function test_adjustMaker_RemoveReaddHasNoHistoricalWeight() public {
        openTaker(takerParams(users.taker1, TAKER_1_MARGIN, SMALL_DELTA));
        uint256 second = openMaker(maker1Params());
        Capacity memory beforeCap = perp.capacity();
        for (uint256 i; i < 10; ++i) {
            _adjustMaker(second, -1000);
            _adjustMaker(second, 1000);
        }
        assertEq(abi.encode(perp.capacity()), abi.encode(beforeCap));
        skip(1 hours);
        assertEq(perp.previewPosition(posIds.maker1).pendingLpFees, perp.previewPosition(second).pendingLpFees);
    }

    function test_adjustTaker_ZeroCapacityReserveIsReceivableUntilSettlement() public {
        openTaker1();
        _outsideBand();
        skip(1 hours);
        PositionPreview memory preview = perp.previewPosition(posIds.taker1);
        assertApproxEqAbs(preview.pendingUtil, preview.pendingReserveUtil, 1);
        perp.touch();
        assertEq(perp.feeFund().insurance, 0);
        assertEq(perp.previewPosition(posIds.maker1).pendingLpFees, 0);
        uint128 margin = perp.solvencyState().totalMargin;
        _settleTaker(users.taker1, posIds.taker1);
        assertEq(perp.feeFund().insurance, preview.pendingReserveUtil);
        assertEq(perp.solvencyState().totalMargin, margin - preview.pendingReserveUtil);
        assertEq(perp.previewPosition(posIds.taker1).pendingReserveUtil, 0);
        _settleTaker(users.taker1, posIds.taker1);
        assertEq(perp.feeFund().insurance, preview.pendingReserveUtil);
    }

    function test_openTaker_ZeroCapacityDoesNotBlockPhysicallySafeOpenOrIncrease() public {
        _outsideBand();
        uint256 taker = openTaker(takerParams(users.taker2, TAKER_2_MARGIN, -SMALL_DELTA));
        assertEq(perp.capacity().short, 0);
        assertGt(perp.openInterest().short, 0);
        vm.prank(users.taker2);
        perp.adjustTaker(adjustTakerParams(taker, 0, -SMALL_DELTA));
        assertEq(perp.positions(taker).delta.amount0(), -2 * SMALL_DELTA);
        (, uint128 shortClose) = perp.physicalCloseCapacity();
        assertGe(shortClose, perp.openInterest().short);
    }

    function test_openTaker_ZeroCapacityAllowsLongOpenAndIncreaseTowardBand() public {
        _setBand(51 * Q96, 55 * Q96);
        uint256 taker = openTaker(takerParams(users.taker1, TAKER_1_MARGIN, SMALL_DELTA));
        assertEq(perp.capacity().long, 0);
        vm.prank(users.taker1);
        perp.adjustTaker(adjustTakerParams(taker, 0, SMALL_DELTA));
        assertEq(perp.positions(taker).delta.amount0(), 2 * SMALL_DELTA);
        (uint128 longClose,) = perp.physicalCloseCapacity();
        assertGe(longClose, perp.openInterest().long);
    }

    function test_previewPosition_VirtualTraversalHandlesEmptyGapAndInitializedBandBoundary() public {
        uint256 remote = openMaker(makerParams(users.maker1, MAKER_1_MARGIN, 36_780, 36_930, RANGE_LIQUIDITY));
        // The band's lower edge sits a hair below the remote range's initialized lower tick.
        uint256 lower = _price(36_780) - _price(36_780) / 1e9;
        _setBand(lower, 2 * INITIAL_INDEX - lower);
        openTaker(takerParams(users.taker1, TAKER_1_MARGIN, SMALL_DELTA));
        skip(1 hours);
        assertGt(perp.previewPosition(remote).pendingLpFees, 0);
        _assertPreviewAndVirtualState(remote);
    }

    function test_previewPosition_VirtualTraversalHandlesEmptyGapAndMultipleInitializedRanges() public {
        openTaker(takerParams(users.taker1, TAKER_1_MARGIN, SMALL_DELTA));
        (int24 currentTick,,,) = perp.poolState();
        int24 boundTick = currentTick / 2 / TICK_SPACING * TICK_SPACING;
        uint256 first =
            openMaker(makerParams(users.maker1, MAKER_1_MARGIN, boundTick + 60, boundTick + 90, RANGE_LIQUIDITY));
        uint256 second =
            openMaker(makerParams(users.maker1, MAKER_1_MARGIN, boundTick + 150, boundTick + 180, RANGE_LIQUIDITY));

        uint256 lower = _price(boundTick);
        _setBand(lower, 2 * INITIAL_INDEX - lower);
        skip(1 hours);

        uint256 firstEarned = perp.previewPosition(first).pendingLpFees;
        uint256 secondEarned = perp.previewPosition(second).pendingLpFees;
        assertGt(firstEarned, 0, "first downward range earned");
        assertGt(secondEarned, 0, "second downward range earned");
        perp.touch();
        assertEq(perp.previewPosition(first).pendingLpFees, firstEarned, "first preview matches settlement");
        assertEq(perp.previewPosition(second).pendingLpFees, secondEarned, "second preview matches settlement");
    }

    function test_touch_BandClampsBoundsAndHandlesEmptyIntervals() public {
        vm.prank(users.owner);
        band.setPriceImpactBound(0.5e18);
        updateBeacon(MAX_INDEX_X96);
        perp.touch();
        assertEq(perp.utilizationBand().upper, MAX_SQRT_PRICE_X96);
        updateBeacon(MIN_INDEX_X96);
        perp.touch();
        assertEq(perp.utilizationBand().lower, MIN_SQRT_PRICE_X96);
    }

    function test_touch_ClippedBandExcludesRemoteMakerButPreservesPastEarnings() public {
        uint256 remote =
            openMaker(makerParams(users.maker1, MAKER_1_MARGIN, LOW_TICK_LOWER, LOW_TICK_UPPER, RANGE_LIQUIDITY));
        openTaker(takerParams(users.taker1, TAKER_1_MARGIN, SMALL_DELTA));
        skip(1 hours);
        uint256 earned = perp.previewPosition(remote).pendingLpFees;
        assertGt(earned, 0);
        _setBand(494 * Q96 / 10, 506 * Q96 / 10);
        skip(1 hours);
        assertEq(perp.previewPosition(remote).pendingLpFees, earned);
        _assertPreviewAndVirtualState(remote);
    }

    function test_adjustTaker_ReserveSettlementOrderConservesPendingReceivables() public {
        uint256 first = openTaker(takerParams(users.taker1, TAKER_1_MARGIN, SMALL_DELTA));
        uint256 second = openTaker(takerParams(users.taker2, TAKER_2_MARGIN, -SMALL_DELTA));
        _outsideBand();
        skip(1 hours);
        uint256 pendingFirst = perp.previewPosition(first).pendingReserveUtil;
        uint256 pendingSecond = perp.previewPosition(second).pendingReserveUtil;
        uint256 snapshot = vm.snapshotState();
        _settleTaker(users.taker1, first);
        assertEq(
            perp.feeFund().insurance + perp.previewPosition(second).pendingReserveUtil, pendingFirst + pendingSecond
        );
        _settleTaker(users.taker2, second);
        bytes memory finalState = abi.encode(perp.feeFund(), perp.solvencyState());
        vm.revertToState(snapshot);
        _settleTaker(users.taker2, second);
        _settleTaker(users.taker1, first);
        assertEq(abi.encode(perp.feeFund(), perp.solvencyState()), finalState);
        assertEq(perp.feeFund().insurance, pendingFirst + pendingSecond);
    }

    function test_liquidateTaker_ZeroCapacityFullLiquidationRealizesLossBeforeFeeDebit() public {
        openTaker1();
        _outsideBand();
        skip(100 days);
        perp.touch();
        uint256 id = posIds.taker1;
        PositionPreview memory pv = perp.previewPosition(id);
        Position memory pos = perp.positions(id);
        uint128 perpAmount = fullTakerAmount(id);
        uint128 total = perp.solvencyState().totalMargin;
        SwapResult memory sr =
            TakerActionExpected.swap(perp, -TAKER_1_PERP_DELTA, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, 0, 0, 0, 0);
        int256 equity = pv.settledMargin + pos.delta.amount1() + sr.delta.amount1();
        assertLt(equity, 0);
        uint256 deficit = uint256(-equity);
        uint256 insurance = perp.feeFund().insurance + pv.pendingReserveUtil;
        uint256 covered = deficit.min(insurance);
        vm.expectEmit(address(perp));
        emit IPerp.UtilizationReserveRealized(id, pv.pendingReserveUtil, 0, pv.pendingReserveUtil);
        vm.expectEmit(address(perp));
        emit IPerp.BadDebtAccounted(deficit, covered, insurance - covered, uint128(deficit - covered));
        vm.expectEmit(address(perp));
        emit IPerp.UtilizationReserveRemovedFromMargin(
            pv.pendingReserveUtil,
            uint128(uint256(total) + covered - pv.pendingReserveUtil)
        );
        vm.prank(users.liquidator);
        perp.liquidateTaker(id, users.liquidationFeeRecipient, perpAmount);
        assertEq(perp.positionOwner(id), address(0));
        assertEq(perp.solvencyState().badDebt, deficit - covered);
        assertEq(perp.solvencyState().totalMargin, uint256(total) + covered - pv.pendingReserveUtil);
        assertEq(perp.feeFund().insurance, insurance - covered);
    }

    function test_backstopTaker_ZeroCapacityCreditsRescueMarginBeforeFees() public {
        openTaker1();
        _outsideBand();
        skip(100 days);
        perp.touch();
        PositionPreview memory preview = perp.previewPosition(posIds.taker1);
        assertGt(preview.pendingReserveUtil, perp.solvencyState().totalMargin);
        vm.prank(users.backstopper);
        perp.backstopTaker(
            posIds.taker1, uint128(preview.pendingUtil), users.positionRecipient, uint64(block.timestamp)
        );
        assertEq(perp.feeFund().insurance, preview.pendingReserveUtil);
        assertEq(perp.positions(posIds.taker1).margin, TAKER_1_MARGIN);
        assertEq(perp.previewPosition(posIds.taker1).pendingReserveUtil, 0);
        assertEq(perp.accountedTvl(), USDC.balanceOf(address(perp)));
    }

    function test_adjustTaker_PartialAndFlipSettleOldSideExactlyOnce() public {
        openTaker1();
        _outsideBand();
        skip(1 hours);
        uint256 reserve = perp.previewPosition(posIds.taker1).pendingReserveUtil;
        vm.prank(users.taker1);
        perp.adjustTaker(adjustTakerParams(posIds.taker1, 0, -SMALL_DELTA));
        assertEq(perp.feeFund().insurance, reserve);
        assertEq(perp.previewPosition(posIds.taker1).pendingReserveUtil, 0);
        skip(1 hours);
        reserve += perp.previewPosition(posIds.taker1).pendingReserveUtil;
        vm.prank(users.taker1);
        perp.adjustTaker(adjustTakerParams(posIds.taker1, 0, -TAKER_1_PERP_DELTA));
        assertEq(perp.feeFund().insurance, reserve);
        assertEq(perp.previewPosition(posIds.taker1).pendingReserveUtil, 0);
        assertEq(perp.positions(posIds.taker1).delta.amount0(), -SMALL_DELTA);
    }

    function test_adjustTaker_OverutilizationBothSidesConserveActualEarnings() public {
        openTaker1();
        openTaker2();
        (,, uint256 amm,) = perp.poolState();
        _setBand(amm * 9998 / 10_000, amm * 10_002 / 10_000);
        int256 extraDelta = 1000;
        uint256 extra = openTaker(takerParams(users.taker1, TAKER_1_MARGIN, extraDelta));
        vm.prank(users.taker1);
        perp.adjustTaker(adjustTakerParams(extra, 0, extraDelta));
        Capacity memory cap = perp.capacity();
        assertGt(cap.long, 0);
        assertGt(cap.short, 0);
        assertLt(cap.long, perp.openInterest().long);
        assertLt(cap.short, perp.openInterest().short);

        skip(1 hours);
        uint256[] memory ids = new uint256[](1);
        ids[0] = posIds.maker1;
        uint256 rewards = _assertOneHourRewards(ids);
        PositionPreview memory longPreview = perp.previewPosition(posIds.taker1);
        PositionPreview memory shortPreview = perp.previewPosition(posIds.taker2);
        PositionPreview memory extraPreview = perp.previewPosition(extra);
        uint256 charges = longPreview.pendingUtil + shortPreview.pendingUtil + extraPreview.pendingUtil;
        uint256 reserve =
            longPreview.pendingReserveUtil + shortPreview.pendingReserveUtil + extraPreview.pendingReserveUtil;
        assertGt(reserve, 0);
        assertLe(rewards + reserve, charges);
        assertLe(charges - rewards - reserve, 8);
        assertEq(perp.feeFund().insurance, 0);
        _settleTaker(users.taker1, posIds.taker1);
        _settleTaker(users.taker2, posIds.taker2);
        _settleTaker(users.taker1, extra);
        assertEq(perp.feeFund().insurance, reserve);
        _assertPreviewAndVirtualState(posIds.maker1);
    }

    function test_openMaker_ZeroCapacityDustReentryCannotClaimPastFees() public {
        openTaker1();
        _outsideBand();
        skip(1 hours);
        uint256 reserve = perp.previewPosition(posIds.taker1).pendingReserveUtil;
        uint256 dustMaker =
            openMaker(makerParams(users.maker1, MAKER_1_MARGIN, NEAR_TICK_LOWER, NEAR_TICK_UPPER, 100_000));
        assertEq(perp.previewPosition(dustMaker).pendingLpFees, 0);
        _wideBand();
        assertGt(perp.capacity().long, perp.openInterest().long);
        assertEq(perp.previewPosition(posIds.maker1).pendingLpFees, 0);
        assertEq(perp.previewPosition(dustMaker).pendingLpFees, 0);
        assertEq(perp.previewPosition(posIds.taker1).pendingReserveUtil, reserve);
        uint256 chargesBefore = perp.previewPosition(posIds.taker1).pendingUtil;
        skip(1 hours);
        uint256 newCharges = perp.previewPosition(posIds.taker1).pendingUtil - chargesBefore;
        uint256 earned = perp.previewPosition(dustMaker).pendingLpFees;
        assertGt(earned, 0);
        assertLt(earned, newCharges / 1000);
        assertEq(perp.previewPosition(posIds.taker1).pendingReserveUtil, reserve);
        _assertPreviewAndVirtualState(dustMaker);
    }

    function test_openMaker_ReentryNewRangeHasSameWeightAsExistingRange() public {
        openTaker(takerParams(users.taker1, TAKER_1_MARGIN, SMALL_DELTA));
        uint256 old =
            openMaker(makerParams(users.maker1, MAKER_1_MARGIN, LOW_TICK_LOWER, LOW_TICK_UPPER, RANGE_LIQUIDITY));
        uint256 existing =
            openMaker(makerParams(users.maker1, MAKER_1_MARGIN, NEAR_TICK_LOWER, NEAR_TICK_UPPER, RANGE_LIQUIDITY));
        skip(1 hours);
        assertGt(perp.previewPosition(old).pendingLpFees, 0);
        _setBand(494 * Q96 / 10, 506 * Q96 / 10);
        _adjustMaker(old, -int128(RANGE_LIQUIDITY));
        assertEq(perp.positionOwner(old), address(0));
        uint256 reentered =
            openMaker(makerParams(users.maker1, MAKER_1_MARGIN, NEAR_TICK_LOWER, NEAR_TICK_UPPER, RANGE_LIQUIDITY));
        _adjustMaker(existing, 0);
        assertEq(perp.previewPosition(reentered).pendingLpFees, 0);
        skip(1 hours);
        assertGt(perp.previewPosition(existing).pendingLpFees, 0);
        assertEq(perp.previewPosition(reentered).pendingLpFees, perp.previewPosition(existing).pendingLpFees);
        _assertPreviewAndVirtualState(reentered);
    }

    function test_openMaker_FragmentationDoesNotIncreaseCapacityOrRewards() public {
        openTaker(takerParams(users.taker1, TAKER_1_MARGIN, SMALL_DELTA));
        openTaker(takerParams(users.taker2, TAKER_2_MARGIN, -SMALL_DELTA));
        uint256 snapshot = vm.snapshotState();
        uint256 consolidated = openMaker(makerParams(users.maker1, MAKER_1_MARGIN, 38_970, 39_240, RANGE_LIQUIDITY));
        Capacity memory cap = perp.capacity();
        skip(1 hours);
        uint256 consolidatedReward = perp.previewPosition(consolidated).pendingLpFees;
        uint256 baseReward = perp.previewPosition(posIds.maker1).pendingLpFees;
        vm.revertToState(snapshot);
        uint256 first = openMaker(makerParams(users.maker1, MAKER_1_MARGIN, 38_970, 39_240, RANGE_LIQUIDITY / 2));
        uint256 second = openMaker(makerParams(users.maker1, MAKER_1_MARGIN, 38_970, 39_240, RANGE_LIQUIDITY / 2));
        assertEq(abi.encode(perp.capacity()), abi.encode(cap));
        skip(1 hours);
        uint256 fragmentedReward =
            perp.previewPosition(first).pendingLpFees + perp.previewPosition(second).pendingLpFees;
        assertLe(fragmentedReward, consolidatedReward);
        assertApproxEqAbs(fragmentedReward, consolidatedReward, 1);
        assertEq(perp.previewPosition(posIds.maker1).pendingLpFees, baseReward);
    }

    function test_openTaker_CrossingsBothSidesPreserveCapacityWeightedEarnings() public {
        uint256[] memory ids = new uint256[](5);
        ids[0] = posIds.maker1;
        ids[1] = openMaker(makerParams(users.maker1, MAKER_1_MARGIN, 39_030, 39_060, RANGE_LIQUIDITY));
        ids[2] = openMaker(makerParams(users.maker1, MAKER_1_MARGIN, 39_090, 39_120, 2 * RANGE_LIQUIDITY));
        ids[3] = openMaker(makerParams(users.maker1, MAKER_1_MARGIN, 39_150, 39_180, RANGE_LIQUIDITY));
        ids[4] = openMaker(makerParams(users.maker1, MAKER_1_MARGIN, 39_210, 39_240, 3 * RANGE_LIQUIDITY / 2));
        openTaker1();
        (int24 upperTick,,,) = perp.poolState();
        assertGt(upperTick, 39_240);
        int256 shortDelta = 3 * TAKER_2_PERP_DELTA / 2;
        uint256 short = openTaker(takerParams(users.taker2, TAKER_2_MARGIN, shortDelta));
        (int24 lowerTick,,,) = perp.poolState();
        assertLt(lowerTick, 39_060);
        _setBand(_price(38_985), _price(39_225));
        skip(1 hours);
        uint256 rewards = _assertOneHourRewards(ids);
        uint256 charges = perp.previewPosition(posIds.taker1).pendingUtil + perp.previewPosition(short).pendingUtil;
        uint256 reserves =
            perp.previewPosition(posIds.taker1).pendingReserveUtil + perp.previewPosition(short).pendingReserveUtil;
        assertLe(rewards + reserves, charges);
        assertLe(charges - rewards - reserves, 24);
        uint256[] memory earned = new uint256[](ids.length);
        for (uint256 i; i < ids.length; i++) {
            earned[i] = perp.previewPosition(ids[i]).pendingLpFees;
        }

        _wideBand();
        vm.prank(users.taker2);
        perp.adjustTaker(adjustTakerParams(short, 0, -shortDelta));
        vm.prank(users.taker1);
        perp.adjustTaker(adjustTakerParams(posIds.taker1, 0, -TAKER_1_PERP_DELTA));
        for (uint256 i; i < ids.length; i++) {
            assertEq(perp.previewPosition(ids[i]).pendingLpFees, earned[i]);
            _assertPreviewAndVirtualState(ids[i]);
        }
    }

    function test_touch_OracleMoveAndParameterSandwichAreProspective() public {
        uint256 taker = openTaker(takerParams(users.taker1, TAKER_1_MARGIN, SMALL_DELTA));
        PriceImpact newPriceImpact = new PriceImpact(users.owner, 0.01e18);
        vm.label(address(newPriceImpact), "newPriceImpact");
        vm.prank(address(governor));
        perp.setPriceImpactModule(newPriceImpact);
        skip(1 hours);
        uint256 earned = perp.previewPosition(posIds.maker1).pendingLpFees;
        updateBeacon(55 * Q96);
        assertEq(perp.previewPosition(posIds.maker1).pendingLpFees, earned);
        perp.touch();
        assertEq(perp.capacity().long, 0);
        assertEq(perp.previewPosition(posIds.maker1).pendingLpFees, earned);
        skip(1 hours);
        perp.touch();
        uint256 reserve = perp.previewPosition(taker).pendingReserveUtil;
        assertGt(reserve, 0);
        assertEq(perp.previewPosition(posIds.maker1).pendingLpFees, earned);
        vm.prank(users.owner);
        newPriceImpact.setPriceImpactBound(0.2e18);
        perp.touch();
        assertGt(perp.capacity().long, 0);
        skip(1 hours);
        assertGt(perp.previewPosition(posIds.maker1).pendingLpFees, earned);
        assertEq(perp.previewPosition(taker).pendingReserveUtil, reserve);
    }

    function test_liquidateTaker_PartialSettlesOriginalSizeOnce() public {
        openTaker1();
        _outsideBand();
        skip(11 hours + 30 minutes);
        uint256 reserve = perp.previewPosition(posIds.taker1).pendingReserveUtil;
        assertGt(reserve, 0);
        uint128 halfAmount = fullTakerAmount(posIds.taker1) / 2;
        vm.prank(users.liquidator);
        perp.liquidateTaker(posIds.taker1, users.liquidationFeeRecipient, halfAmount);
        assertEq(perp.positions(posIds.taker1).delta.amount0(), TAKER_1_PERP_DELTA / 2);
        assertEq(perp.feeFund().insurance, reserve);
        assertEq(perp.previewPosition(posIds.taker1).pendingReserveUtil, 0);
        skip(1 minutes);
        reserve += perp.previewPosition(posIds.taker1).pendingReserveUtil;
        _settleTaker(users.taker1, posIds.taker1);
        assertEq(perp.feeFund().insurance, reserve);
        assertEq(perp.previewPosition(posIds.taker1).pendingReserveUtil, 0);
    }

    function test_touch_ForwardsDistinctSpotsEmasAndMarkToBand() public {
        upgradeToPerpMock(perp);
        openTaker(takerParams(users.taker1, TAKER_1_MARGIN, SMALL_DELTA));
        vm.prank(address(governor));
        perp.setPricingModule(pricing);
        updateBeacon(55 * Q96);
        skip(EMA_WINDOW);
        (,, uint256 amm,) = perp.poolState();
        uint256 snapshot = vm.snapshotState();
        perp.touch();
        PricePair memory emas = PerpMock(address(perp)).emas();
        uint256 mark = perp.rates().lastMark;
        vm.revertToState(snapshot);
        assertNotEq(amm, uint256(emas.ammPrice));
        assertNotEq(uint256(emas.index), 55 * Q96);
        assertNotEq(mark, 55 * Q96);
        vm.expectCall(
            address(band),
            abi.encodeCall(
                IPriceImpact.sqrtPriceBounds, (amm, 55 * Q96, uint256(emas.ammPrice), uint256(emas.index), mark)
            )
        );
        perp.touch();
    }

    // Helpers

    function _poolState() internal view returns (bytes memory) {
        (int24 tick, uint160 price, uint256 amm, uint128 liquidity) = perp.poolState();
        return abi.encode(tick, price, amm, liquidity);
    }

    function _assertCachedCapacityAndNextInterval() internal {
        Capacity memory expectedCap = makerCapacity(perp, perp.makerDetails(posIds.maker1));
        Capacity memory cap = perp.capacity();
        // Independent range integration and per-segment traversal can differ by one final whole-base floor.
        assertApproxEqAbs(cap.long, expectedCap.long, 1, "long cache matches independent range scan");
        assertApproxEqAbs(cap.short, expectedCap.short, 1, "short cache matches independent range scan");
        OpenInterest memory oi = perp.openInterest();
        uint256 longUtil = cap.long == 0 ? E6 : (uint256(oi.long) * E6 / cap.long).min(E6);
        uint256 shortUtil = cap.short == 0 ? E6 : (uint256(oi.short) * E6 / cap.short).min(E6);
        Rates memory rates = perp.rates();
        assertEq(rates.longUtilFeePerDay, longUtil * 1e12, "unit-slope curve uses post-state long capacity");
        assertEq(rates.shortUtilFeePerDay, shortUtil * 1e12, "unit-slope curve uses post-state short capacity");

        uint256 snapshot = vm.snapshotState();
        Cumulatives memory before = perp.cumulatives();
        uint256 markedDays = (1 hours * Q96 / ONE_DAY).fullMulDiv(rates.lastMark, Q96);
        uint256 longFee = markedDays.mulWad(rates.longUtilFeePerDay);
        uint256 shortFee = markedDays.mulWad(rates.shortUtilFeePerDay);
        skip(1 hours);
        PositionPreview memory long = perp.previewPosition(posIds.taker1);
        PositionPreview memory short = perp.previewPosition(posIds.taker2);
        assertEq(
            long.pendingUtil,
            uint256(uint128(perp.positions(posIds.taker1).delta.amount0()))
                .fullMulDivUp(
                    before.longUtilPaymentsX96 + longFee - perp.takerDetails(posIds.taker1).lastUtilPaymentsX96, Q96
                )
        );
        assertEq(
            short.pendingUtil,
            uint256(-int256(perp.positions(posIds.taker2).delta.amount0()))
                .fullMulDivUp(
                    before.shortUtilPaymentsX96 + shortFee - perp.takerDetails(posIds.taker2).lastUtilPaymentsX96, Q96
                )
        );
        perp.touch();
        assertEq(perp.cumulatives().longUtilPaymentsX96, before.longUtilPaymentsX96 + longFee);
        assertEq(perp.cumulatives().shortUtilPaymentsX96, before.shortUtilPaymentsX96 + shortFee);
        assertEq(abi.encode(perp.previewPosition(posIds.taker1)), abi.encode(long));
        assertEq(abi.encode(perp.previewPosition(posIds.taker2)), abi.encode(short));
        vm.revertToState(snapshot);
    }

    /// @dev Settles a taker's pending utilization and reserve without trading.
    function _settleTaker(address holder, uint256 posId) internal {
        vm.prank(holder);
        perp.adjustTaker(takerMarginParams(posId, 0));
    }

    /// @dev Adjusts the liquidity of a maker 1 position.
    function _adjustMaker(uint256 posId, int128 liquidityDelta) internal {
        vm.prank(users.maker1);
        perp.adjustMaker(adjustMakerParams(posId, 0, liquidityDelta));
    }

    /// @dev Production PriceImpact bounds the band symmetrically around the mark, and the pricing module pins the mark
    /// to the index, so the band [lower, upper] (prices, X96) is set by moving the index to its midpoint and the bound
    /// to its relative half-width.
    function _setBand(uint256 lower, uint256 upper) internal {
        updateBeacon((lower + upper) / 2);
        vm.prank(users.owner);
        band.setPriceImpactBound((upper - lower).fullMulDiv(WAD, lower + upper));
        perp.touch();
    }

    /// @dev About $0.5 to $99.5 around the initial $50 mark.
    function _wideBand() internal {
        updateBeacon(INITIAL_INDEX);
        vm.prank(users.owner);
        band.setPriceImpactBound(WIDE_BAND);
        perp.touch();
    }

    function _price(int24 tick) internal pure returns (uint256) {
        uint256 sqrtPrice = TickMath.getSqrtPriceAtTick(tick);
        return sqrtPrice.fullMulDiv(sqrtPrice, Q96);
    }

    function _outsideBand() internal {
        _setBand(45 * Q96, 49 * Q96);
        assertEq(perp.capacity().long, 0);
        assertEq(perp.capacity().short, 0);
    }

    /// @dev Asserts a maker 1 position's preview settles exactly as an adjustment does.
    function _assertPreviewAndVirtualState(uint256 posId) internal {
        int256 settled = perp.previewPosition(posId).settledMargin;
        _adjustMaker(posId, 0);
        assertEq(int256(uint256(perp.positions(posId).margin)), settled);
    }

    function _assertOneHourRewards(uint256[] memory ids) internal view returns (uint256 earned) {
        (, uint160 price,,) = perp.poolState();
        UtilizationBand memory bounds = perp.utilizationBand();
        uint256[] memory longParts = new uint256[](ids.length);
        uint256[] memory shortParts = new uint256[](ids.length);
        uint256 totalLong;
        uint256 totalShort;
        for (uint256 i; i < ids.length; i++) {
            (longParts[i], shortParts[i]) = UtilizationReference.capacityX64(perp.makerDetails(ids[i]), price, bounds);
            totalLong += longParts[i];
            totalShort += shortParts[i];
        }
        Capacity memory cap = perp.capacity();
        OpenInterest memory oi = perp.openInterest();
        assertApproxEqAbs(cap.long, totalLong >> 64, 1, "long capacity matches maker ranges");
        assertApproxEqAbs(cap.short, totalShort >> 64, 1, "short capacity matches maker ranges");
        // One hour costs 1 / 24 of the cached daily rate on each eligible perp, valued at the cached mark.
        Rates memory rates = perp.rates();
        uint256 longReward =
            (totalLong >> 64).min(oi.long).fullMulDiv(rates.lastMark, Q96) * rates.longUtilFeePerDay / WAD / 24;
        uint256 shortReward =
            (totalShort >> 64).min(oi.short).fullMulDiv(rates.lastMark, Q96) * rates.shortUtilFeePerDay / WAD / 24;
        uint256 dust = 4 * ids.length + 4;
        for (uint256 i; i < ids.length; i++) {
            uint256 expected;
            if (totalLong != 0) expected += longReward.fullMulDiv(longParts[i], totalLong);
            if (totalShort != 0) expected += shortReward.fullMulDiv(shortParts[i], totalShort);
            uint256 actual = perp.previewPosition(ids[i]).pendingLpFees;
            assertApproxEqAbs(actual, expected, dust, "maker's capacity-weighted reward");
            earned += actual;
        }
        assertApproxEqAbs(earned, longReward + shortReward, dust, "all maker rewards allocated");
    }
}
