// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {FixedPointMathLib} from "solady/src/utils/FixedPointMathLib.sol";
import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import {IPerp} from "src/interfaces/IPerp.sol";
import {IPriceImpact} from "src/interfaces/modules/IPriceImpact.sol";
import {
    E6,
    MAX_INDEX_X96,
    MAX_SQRT_PRICE_X96,
    MIN_INDEX_X96,
    MIN_OPENING_MARGIN,
    MIN_SQRT_PRICE_X96,
    MIN_TICK,
    POOL_MANAGER,
    Q96,
    TICK_SPACING,
    USDC,
    WAD
} from "src/libraries/Constants.sol";
import {
    Capacity,
    Modules,
    OpenInterest,
    Position,
    PositionPreview,
    PricePair,
    Rates,
    SolvencyState,
    SwapResult,
    UtilizationBand
} from "src/libraries/Structs.sol";
import {Fees} from "src/modules/Fees.sol";
import {PriceImpact} from "src/modules/PriceImpact.sol";

import {Base} from "../../Base.sol";
import {PerpMock} from "../../mocks/PerpMock.sol";
import {TakerActionExpected} from "../../utils/TakerActionExpected.sol";
import {UtilizationPerpBase} from "../../utils/UtilizationPerpBase.sol";
import {UtilizationReference} from "../../utils/UtilizationReference.sol";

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
        _setBand(_price(39000), amm + amm / 1e6);
        (uint256 lower, uint256 upper) = band.sqrtPriceBounds(0, 0, 0, 0, perp.rates().lastMark);
        assertEq(perp.utilizationBand().lower, lower);
        assertEq(perp.utilizationBand().upper, upper);
        Capacity memory expected = makerCapacity(perp, perp.makerDetails(posIds.maker1));
        assertEq(perp.capacity().long, expected.long);
        assertEq(perp.capacity().short, expected.short);
        assertGt(perp.capacity().long, 1000 * perp.capacity().short);

        _setBand(amm - amm / 1e6, _price(39240));
        expected = makerCapacity(perp, perp.makerDetails(posIds.maker1));
        assertEq(perp.capacity().long, expected.long);
        assertEq(perp.capacity().short, expected.short);
        assertGt(perp.capacity().short, 1000 * perp.capacity().long);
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
        uint256 remote = openMaker(makerParams(users.maker1, MAKER_1_MARGIN, 36780, 36930, RANGE_LIQUIDITY));
        // The band's lower edge sits a hair below the remote range's initialized lower tick.
        uint256 lower = _price(36780) - _price(36780) / 1e9;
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

        _wideBand();
        assertGt(perp.capacity().long, 0);
        assertGt(perp.capacity().short, 0);
        vm.prank(users.owner);
        band.setPriceImpactBound(0);
        perp.touch();
        uint256 sqrtIndex = INITIAL_INDEX.mulSqrt(Q96);
        assertEq(perp.utilizationBand().lower, sqrtIndex);
        assertEq(perp.utilizationBand().upper, sqrtIndex);
        assertEq(perp.capacity().long, 0);
        assertEq(perp.capacity().short, 0);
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
            pv.pendingReserveUtil, uint128(uint256(total) + covered - pv.pendingReserveUtil)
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
        _setBand(amm * 9998 / 10000, amm * 10002 / 10000);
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
        uint256 consolidated = openMaker(makerParams(users.maker1, MAKER_1_MARGIN, 38970, 39240, RANGE_LIQUIDITY));
        Capacity memory cap = perp.capacity();
        skip(1 hours);
        uint256 consolidatedReward = perp.previewPosition(consolidated).pendingLpFees;
        uint256 baseReward = perp.previewPosition(posIds.maker1).pendingLpFees;
        vm.revertToState(snapshot);
        uint256 first = openMaker(makerParams(users.maker1, MAKER_1_MARGIN, 38970, 39240, RANGE_LIQUIDITY / 2));
        uint256 second = openMaker(makerParams(users.maker1, MAKER_1_MARGIN, 38970, 39240, RANGE_LIQUIDITY / 2));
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
        ids[1] = openMaker(makerParams(users.maker1, MAKER_1_MARGIN, 39030, 39060, RANGE_LIQUIDITY));
        ids[2] = openMaker(makerParams(users.maker1, MAKER_1_MARGIN, 39090, 39120, 2 * RANGE_LIQUIDITY));
        ids[3] = openMaker(makerParams(users.maker1, MAKER_1_MARGIN, 39150, 39180, RANGE_LIQUIDITY));
        ids[4] = openMaker(makerParams(users.maker1, MAKER_1_MARGIN, 39210, 39240, 3 * RANGE_LIQUIDITY / 2));
        openTaker1();
        (int24 upperTick,,,) = perp.poolState();
        assertGt(upperTick, 39240);
        int256 shortDelta = 3 * TAKER_2_PERP_DELTA / 2;
        uint256 short = openTaker(takerParams(users.taker2, TAKER_2_MARGIN, shortDelta));
        (int24 lowerTick,,,) = perp.poolState();
        assertLt(lowerTick, 39060);
        _setBand(_price(38985), _price(39225));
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

/// @dev Utilization behavior on the default market, or on one created from the default modules with production fees
/// or band, where swap fees, funding and the protocol fee are all live.
contract UtilizationDefaultPerpTest is Base {
    using FixedPointMathLib for uint256;
    using SafeTransferLib for address;

    /// @dev Maker margin well above what the ranges below need.
    uint128 internal constant FUNDED_MAKER_MARGIN = 400e6;
    /// @dev Taker margin well above what the sizes below need.
    uint128 internal constant FUNDED_TAKER_MARGIN = 50e6;
    /// @dev USD the far-below range holds.
    uint256 internal constant FAR_BELOW_AMOUNT1 = 5e6;

    // Happy paths

    function test_adjustMaker_OutOfBandLiquidityLetsInBandMakerWithdraw() public {
        Modules memory m = modules;
        m.fees = deployProductionFees();
        perp = createPerp(m);
        uint256 inBand = openMaker(
            makerParams(users.maker1, FUNDED_MAKER_MARGIN, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, MAKER_1_LIQUIDITY)
        );
        openMaker(makerParams(users.maker2, FUNDED_MAKER_MARGIN, MAKER_1_TICK_UPPER, 40080, MAKER_1_LIQUIDITY));
        openTaker(takerParams(users.taker1, FUNDED_TAKER_MARGIN, 0.3e6));

        _openFarBelowRange();
        vm.prank(users.maker1);
        perp.adjustMaker(adjustMakerParams(inBand, 0, -int128(MAKER_1_LIQUIDITY)));
        assertEq(perp.capacity().long, 0);
    }

    function test_touch_RewardsConserveTakerPaymentsAndMatchPreview() public {
        uint256[4] memory makers = [
            openMaker(
                makerParams(
                    users.maker1, FUNDED_MAKER_MARGIN, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, MAKER_1_LIQUIDITY
                )
            ),
            openMaker(makerParams(users.maker1, FUNDED_MAKER_MARGIN, BELOW_TICK_LOWER, BELOW_TICK_UPPER, 200e6)),
            openMaker(makerParams(users.maker1, FUNDED_MAKER_MARGIN, MAKER_1_TICK_UPPER, MAKER_2_TICK_UPPER, 200e6)),
            openMaker(makerParams(users.maker1, FUNDED_MAKER_MARGIN, 45000, 45600, 50e6))
        ];
        uint256[2] memory takers = [
            openTaker(takerParams(users.taker1, FUNDED_TAKER_MARGIN, 0.3e6)),
            openTaker(takerParams(users.taker2, FUNDED_TAKER_MARGIN, -0.2e6))
        ];

        uint256 timestamp = block.timestamp;
        uint256 credited;
        uint256 paid;
        uint256 reserved;
        for (uint256 step; step < 4; ++step) {
            uint256[4] memory before;
            for (uint256 i; i < 4; ++i) {
                before[i] = perp.previewPosition(makers[i]).pendingLpFees;
            }
            (uint256 paidBefore, uint256 reservedBefore) = _takerUtil(takers);
            timestamp += 3 hours;
            vm.warp(timestamp);
            uint256[4] memory previewed;
            for (uint256 i; i < 4; ++i) {
                previewed[i] = perp.previewPosition(makers[i]).pendingLpFees;
            }
            perp.touch();
            for (uint256 i; i < 4; ++i) {
                uint256 accrued = perp.previewPosition(makers[i]).pendingLpFees;
                assertEq(accrued, previewed[i], "preview must equal accrued");
                credited += accrued - before[i];
            }
            (uint256 paidAfter, uint256 reservedAfter) = _takerUtil(takers);
            paid += paidAfter - paidBefore;
            reserved += reservedAfter - reservedBefore;
        }
        assertEq(perp.previewPosition(makers[3]).pendingLpFees, 0, "out-of-band range earns nothing");
        assertGt(credited, 0);
        assertLe(credited, paid - reserved, "makers credited more than takers paid");
        assertLe(paid - reserved - credited, 50, "reward leakage beyond rounding");
    }

    function test_previewPosition_RewardsMatchAccrualAcrossSwapsAndSettlement() public {
        uint256[3] memory makers = [
            openMaker(
                makerParams(
                    users.maker1, FUNDED_MAKER_MARGIN, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, MAKER_1_LIQUIDITY
                )
            ),
            openMaker(makerParams(users.maker1, FUNDED_MAKER_MARGIN, BELOW_TICK_LOWER, BELOW_TICK_UPPER, 200e6)),
            openMaker(makerParams(users.maker1, FUNDED_MAKER_MARGIN, MAKER_1_TICK_UPPER, MAKER_2_TICK_UPPER, 200e6))
        ];
        openTaker(takerParams(users.taker1, FUNDED_TAKER_MARGIN, 0.3e6));
        openTaker(takerParams(users.taker2, FUNDED_TAKER_MARGIN, -0.2e6));

        uint256 timestamp = block.timestamp;
        for (uint256 step; step < 6; ++step) {
            timestamp += 2 hours;
            vm.warp(timestamp);
            if (step % 2 == 1) {
                int256 perpDelta = step == 3 ? int256(-0.25e6) : int256(0.15e6);
                openTaker(takerParams(perpDelta > 0 ? users.taker1 : users.taker2, FUNDED_TAKER_MARGIN, perpDelta));
                timestamp += 1 hours;
                vm.warp(timestamp);
            }
            uint256[3] memory previewed;
            for (uint256 i; i < 3; ++i) {
                previewed[i] = perp.previewPosition(makers[i]).pendingLpFees;
            }
            perp.touch();
            for (uint256 i; i < 3; ++i) {
                assertEq(perp.previewPosition(makers[i]).pendingLpFees, previewed[i], "preview must equal accrued");
            }
        }
        for (uint256 i; i < 3; ++i) {
            PositionPreview memory preview = perp.previewPosition(makers[i]);
            assertGt(preview.pendingLpFees, 0, "in-band maker earned");
            vm.prank(users.maker1);
            perp.adjustMaker(makerMarginParams(makers[i], 0));
            assertEq(int256(uint256(perp.positions(makers[i]).margin)), preview.settledMargin, "settles the preview");
        }
    }

    function test_touch_IndexMoveBeyondBandZeroesBothSides() public {
        Modules memory m = modules;
        m.priceImpact = new PriceImpact(users.owner, PRODUCTION_PRICE_IMPACT_BOUND);
        m.fees = deployProductionFees();
        perp = createPerp(m);
        openMaker(
            makerParams(
                users.maker1, 10 * FUNDED_MAKER_MARGIN, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, 10 * MAKER_1_LIQUIDITY
            )
        );
        openTaker(takerParams(users.taker1, FUNDED_TAKER_MARGIN, 0.3e6));
        openTaker(takerParams(users.taker2, FUNDED_TAKER_MARGIN, -0.3e6));

        updateBeacon(INITIAL_INDEX * 1015 / 1000);
        perp.touch();
        assertGt(perp.capacity().long, 0);
        assertGt(perp.capacity().short, 0);
        updateBeacon(INITIAL_INDEX * 1025 / 1000);
        perp.touch();
        assertEq(abi.encode(perp.capacity()), abi.encode(Capacity(0, 0)));
    }

    function test_openMaker_CapacityIgnoresCheapFarBelowRange() public {
        Modules memory m = modules;
        m.fees = deployProductionFees();
        perp = createPerp(m);
        uint256 near = openMaker(
            makerParams(users.maker1, FUNDED_MAKER_MARGIN, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, MAKER_1_LIQUIDITY)
        );
        uint256 taker = openTaker(takerParams(users.taker2, FUNDED_TAKER_MARGIN, -0.7e6));
        uint128 capacityBefore = perp.capacity().short;
        uint64 feeBefore = perp.rates().shortUtilFeePerDay;
        (uint128 longCloseBefore,) = perp.physicalCloseCapacity();

        uint256 attacker = _openFarBelowRange();
        assertEq(perp.capacity().short, capacityBefore);
        assertEq(perp.rates().shortUtilFeePerDay, feeBefore);
        (uint128 longCloseAfter,) = perp.physicalCloseCapacity();
        assertGt(longCloseAfter - longCloseBefore, 1e12, "physical close capacity still counts it");

        uint256 nearBefore = perp.previewPosition(near).pendingLpFees;
        vm.warp(block.timestamp + 1 days);
        perp.touch();
        assertApproxEqAbs(
            perp.previewPosition(near).pendingLpFees - nearBefore, perp.previewPosition(taker).pendingUtil, 1
        );
        assertEq(perp.previewPosition(attacker).pendingLpFees, 0);
    }

    function test_touch_GasBoundedByTicksInBand() public {
        openMaker(makerParams(users.maker2, 10 * FUNDED_MAKER_MARGIN, MAKER_2_TICK_LOWER, MAKER_2_TICK_UPPER, 2_000e6));
        openTaker(takerParams(users.taker1, FUNDED_TAKER_MARGIN, 0.3e6));
        openTaker(takerParams(users.taker2, FUNDED_TAKER_MARGIN, -0.3e6));
        for (uint256 i; i < 64; ++i) {
            int24 tickLower = int24(38100) + int24(int256(i)) * TICK_SPACING;
            if (tickLower >= 39090 && tickLower < 39150) continue;
            openMaker(makerParams(users.maker1, uint128(MIN_OPENING_MARGIN), tickLower, tickLower + TICK_SPACING, 1e6));
        }
        vm.warp(block.timestamp + 1 hours);
        uint256 first = _coldTouchGas();
        uint256 sameBlock = _coldTouchGas();
        assertLt(sameBlock, first, "same-block touch skips reward distribution");
        assertLt(first, 3_000_000);
        assertLt(sameBlock, 1_000_000);
    }

    function test_adjustTaker_WithdrawalSettlesReserveAndSocializesPayout() public {
        openMaker1();
        openMaker2();
        openTaker1();
        openTaker2();
        moveIndexAndSettle(perp, INITIAL_INDEX / 2, 1 days);

        uint128 perpAmount = fullTakerAmount(posIds.taker1);
        vm.prank(users.liquidator);
        perp.liquidateTaker(posIds.taker1, users.liquidationFeeRecipient, perpAmount);

        SolvencyState memory solvencyBefore = perp.solvencyState();
        assertGt(solvencyBefore.badDebt, 0);
        uint256 holderBalanceBefore = USDC.balanceOf(users.taker2);
        uint256 reserve = perp.previewPosition(posIds.taker2).pendingReserveUtil;
        assertGt(reserve, 0, "exercise reserve settlement before the payout");

        // taker2 is short and in profit after the crash; withdrawing margin routes a
        // socialized payout through transferMargin while bad debt is outstanding
        uint128 withdrawal = 1e6;
        vm.prank(users.taker2);
        perp.adjustTaker(takerMarginParams(posIds.taker2, -int128(withdrawal)));

        SolvencyState memory solvencyAfter = perp.solvencyState();
        uint256 received = USDC.balanceOf(users.taker2) - holderBalanceBefore;

        assertLt(received, withdrawal, "withdrawal was haircut");
        uint256 reserveRepay = reserve.min(solvencyBefore.badDebt);
        assertEq(
            solvencyBefore.badDebt - solvencyAfter.badDebt,
            withdrawal - received + reserveRepay,
            "reserve settlement and haircut extinguished bad debt"
        );
        assertEq(
            solvencyBefore.totalMargin - solvencyAfter.totalMargin,
            received + reserve - reserveRepay,
            "margin debited only by payouts and finalized reserve"
        );
    }

    // Helpers

    /// @dev Opens, as the attacker, a cheap range at the bottom of the tick space: it adds long-close depth but sits
    /// far outside any utilization band.
    function _openFarBelowRange() internal returns (uint256) {
        uint160 sqrtLower = TickMath.getSqrtPriceAtTick(MIN_TICK);
        uint160 sqrtUpper = TickMath.getSqrtPriceAtTick(MIN_TICK + TICK_SPACING);
        uint128 liquidity = LiquidityAmounts.getLiquidityForAmount1(sqrtLower, sqrtUpper, FAR_BELOW_AMOUNT1);
        return openMaker(
            makerParams(users.attacker, uint128(MIN_OPENING_MARGIN), MIN_TICK, MIN_TICK + TICK_SPACING, liquidity)
        );
    }

    function _takerUtil(uint256[2] memory takers) internal view returns (uint256 paid, uint256 reserved) {
        for (uint256 i; i < 2; ++i) {
            PositionPreview memory preview = perp.previewPosition(takers[i]);
            paid += preview.pendingUtil;
            reserved += preview.pendingReserveUtil;
        }
    }

    function _coldTouchGas() internal returns (uint256 used) {
        vm.cool(address(perp));
        vm.cool(address(POOL_MANAGER));
        uint256 start = gasleft();
        perp.touch();
        used = start - gasleft();
    }
}
