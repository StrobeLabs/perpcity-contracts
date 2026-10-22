// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {PerpMock} from "../../mocks/PerpMock.sol";
import {UtilizationPerpBase} from "../../utils/UtilizationPerpBase.sol";
import {IPerp} from "src/interfaces/IPerp.sol";
import {IPriceImpact} from "src/interfaces/modules/IPriceImpact.sol";
import {TakerActionExpected} from "../../utils/TakerActionExpected.sol";
import "src/libraries/Structs.sol";
import "src/libraries/Constants.sol";

import {UtilizationReference} from "../../utils/UtilizationReference.sol";
import {PriceImpact} from "src/modules/PriceImpact.sol";
import {Fees as RealFees} from "src/modules/Fees.sol";
import {Pricing as RealPricing} from "src/modules/Pricing.sol";

import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";

import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import {FixedPointMathLib} from "solady/src/utils/FixedPointMathLib.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";

/// @dev All maker/taker actions, touch and accrual-capable setters refresh strict-band utilization capacity.
/// This suite owns allocation, traversal and capacity behavior; entry-point suites assert their own changes.
contract UtilizationTest is UtilizationPerpBase {
    using SafeTransferLib for address;
    using FixedPointMathLib for uint256;

    PriceImpact internal band;
    uint256 internal makerId;

    function setUp() public override {
        super.setUp();
        band = new PriceImpact(users.owner, WIDE_BAND);
        configureUtilization(
            new RealFees(users.owner, 0, 0, RealFees.LpFeeConfig(0, 0, 1, 0, 1e6), 0.8e18, WAD, WAD, 0), band
        );
        makerId = _maker(MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, MAKER_1_LIQUIDITY);
    }

    // Happy paths

    function test_physicalCapacity_OutOfBandLiquidityLetsInBandMakerWithdraw() public {
        Modules memory m = modules;
        m.fees = deployFees();
        perp = createPerp(m);
        uint256 below = _openFundedMaker(38700, 39540, 335e6, 400e6);
        _openFundedMaker(39540, 40080, 335e6, 400e6);
        _openFundedTaker(50e6, 0.3e6);

        _openFarBelowRange();
        vm.prank(perp.positionOwner(below));
        perp.adjustMaker(AdjustMakerParams(below, 0, -int128(335e6), 0, 0, EXPIRE_AFTER));
        assertEq(perp.capacity().long, 0);
    }

    function test_capacity_UsesStrictBandAndClosingDirection() public {
        // A symmetric band cannot end exactly at the AMM price, so each band reaches a hair past it.
        (,, uint256 amm,) = perp.poolState();
        _setBand(_price(39000), amm + amm / 1e6);
        (uint256 lower, uint256 upper) = band.sqrtPriceBounds(0, 0, 0, 0, perp.rates().lastMark);
        assertEq(perp.utilizationBand().lower, lower);
        assertEq(perp.utilizationBand().upper, upper);
        Capacity memory expected = makerCapacity(perp, perp.makerDetails(makerId));
        assertEq(perp.capacity().long, expected.long);
        assertEq(perp.capacity().short, expected.short);
        assertGt(perp.capacity().long, 1000 * perp.capacity().short);

        _setBand(amm - amm / 1e6, _price(39240));
        expected = makerCapacity(perp, perp.makerDetails(makerId));
        assertEq(perp.capacity().long, expected.long);
        assertEq(perp.capacity().short, expected.short);
        assertGt(perp.capacity().short, 1000 * perp.capacity().long);
    }

    function test_accrual_RewardsLongClosingLiquidityOnly() public {
        uint256 below = _maker(38820, 38970, 10_000_000);
        uint256 above = _maker(39300, 39450, 10_000_000);
        uint256 taker = _taker(100_000);
        skip(1 hours);
        assertGt(perp.previewPosition(below).pendingLpFees, 0);
        assertEq(perp.previewPosition(above).pendingLpFees, 0);
        assertGt(perp.previewPosition(taker).pendingUtil, 0);
        _assertPreviewAndVirtualState(below);
    }

    function test_accrual_RewardsShortClosingLiquidityOnly() public {
        uint256 below = _maker(38820, 38970, 10_000_000);
        uint256 above = _maker(39300, 39450, 10_000_000);
        _taker(-100_000);
        skip(1 hours);
        assertEq(perp.previewPosition(below).pendingLpFees, 0);
        assertGt(perp.previewPosition(above).pendingLpFees, 0);
        _assertPreviewAndVirtualState(above);
    }

    function test_bandChange_PreservesOldPeriodAndExcludesFutureRewards() public {
        uint256 taker = _taker(400_000);
        skip(1 hours);
        uint256 earned = perp.previewPosition(makerId).pendingLpFees;
        assertGt(earned, 0);
        _outsideBand();
        assertEq(perp.previewPosition(makerId).pendingLpFees, earned);
        skip(1 hours);
        assertEq(perp.previewPosition(makerId).pendingLpFees, earned);
        assertGt(perp.previewPosition(taker).pendingReserveUtil, 0);
        _assertPreviewAndVirtualState(makerId);
    }

    function test_capacity_RemoveReaddHasNoHistoricalWeight() public {
        _taker(100_000);
        uint256 second = _maker(MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, MAKER_1_LIQUIDITY);
        Capacity memory beforeCap = perp.capacity();
        for (uint256 i; i < 10; ++i) {
            _adjustMaker(second, -1000);
            _adjustMaker(second, 1000);
        }
        assertEq(abi.encode(perp.capacity()), abi.encode(beforeCap));
        skip(1 hours);
        assertEq(perp.previewPosition(makerId).pendingLpFees, perp.previewPosition(second).pendingLpFees);
    }

    function test_zeroCapacity_ReserveIsReceivableUntilSettlement() public {
        uint256 taker = _taker(400_000);
        _outsideBand();
        skip(1 hours);
        PositionPreview memory preview = perp.previewPosition(taker);
        assertApproxEqAbs(preview.pendingUtil, preview.pendingReserveUtil, 1);
        perp.touch();
        assertEq(perp.feeFund().insurance, 0);
        assertEq(perp.previewPosition(makerId).pendingLpFees, 0);
        uint128 margin = perp.solvencyState().totalMargin;
        _settle(taker, 0, 0);
        assertEq(perp.feeFund().insurance, preview.pendingReserveUtil);
        assertEq(perp.solvencyState().totalMargin, margin - preview.pendingReserveUtil);
        assertEq(perp.previewPosition(taker).pendingReserveUtil, 0);
        _settle(taker, 0, 0);
        assertEq(perp.feeFund().insurance, preview.pendingReserveUtil);
    }

    function test_zeroCapacity_DoesNotBlockPhysicallySafeOpenOrIncrease() public {
        _outsideBand();
        uint256 taker = _taker(-100_000);
        assertEq(perp.capacity().short, 0);
        assertGt(perp.openInterest().short, 0);
        _settle(taker, 0, -100_000);
        assertEq(perp.positions(taker).delta.amount0(), -200_000);
        (, uint128 shortClose) = perp.physicalCloseCapacity();
        assertGe(shortClose, perp.openInterest().short);
    }

    function test_zeroCapacity_AllowsLongOpenAndIncreaseTowardBand() public {
        _setBand(51 * Q96, 55 * Q96);
        uint256 taker = _taker(100_000);
        assertEq(perp.capacity().long, 0);
        _settle(taker, 0, 100_000);
        assertEq(perp.positions(taker).delta.amount0(), 200_000);
        (uint128 longClose,) = perp.physicalCloseCapacity();
        assertGe(longClose, perp.openInterest().long);
    }

    function test_virtualTraversal_HandlesEmptyGapAndInitializedBandBoundary() public {
        uint256 remote = _maker(36780, 36930, 10_000_000);
        // The band's lower edge sits a hair below the remote range's initialized lower tick.
        uint256 lower = _price(36780) - _price(36780) / 1e9;
        _setBand(lower, 2 * INITIAL_INDEX - lower);
        _taker(100_000);
        skip(1 hours);
        assertGt(perp.previewPosition(remote).pendingLpFees, 0);
        _assertPreviewAndVirtualState(remote);
    }

    function test_virtualTraversal_HandlesEmptyGapAndMultipleInitializedRanges() public {
        _taker(100_000);
        (int24 currentTick,,,) = perp.poolState();
        int24 boundTick = currentTick / 2 / TICK_SPACING * TICK_SPACING;
        uint256 first = _maker(boundTick + 60, boundTick + 90, 10_000_000);
        uint256 second = _maker(boundTick + 150, boundTick + 180, 10_000_000);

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

    function test_band_ClampsBoundsAndHandlesEmptyIntervals() public {
        vm.prank(users.owner);
        band.setPriceImpactBound(0.5e18);
        updateBeacon(MAX_INDEX_X96);
        perp.touch();
        assertEq(perp.utilizationBand().upper, MAX_SQRT_PRICE_X96);
        updateBeacon(MIN_INDEX_X96);
        perp.touch();
        assertEq(perp.utilizationBand().lower, MIN_SQRT_PRICE_X96);
    }

    function test_clippedBand_ExcludesRemoteMakerButPreservesPastEarnings() public {
        uint256 remote = _maker(38820, 38970, 10_000_000);
        _taker(100_000);
        skip(1 hours);
        uint256 earned = perp.previewPosition(remote).pendingLpFees;
        assertGt(earned, 0);
        _setBand(494 * Q96 / 10, 506 * Q96 / 10);
        skip(1 hours);
        assertEq(perp.previewPosition(remote).pendingLpFees, earned);
        _assertPreviewAndVirtualState(remote);
    }

    function test_reserve_SettlementOrderConservesPendingReceivables() public {
        uint256 first = _taker(100_000);
        uint256 second = _taker(-100_000);
        _outsideBand();
        skip(1 hours);
        uint256 pendingFirst = perp.previewPosition(first).pendingReserveUtil;
        uint256 pendingSecond = perp.previewPosition(second).pendingReserveUtil;
        uint256 snapshot = vm.snapshotState();
        _settle(first, 0, 0);
        assertEq(
            perp.feeFund().insurance + perp.previewPosition(second).pendingReserveUtil, pendingFirst + pendingSecond
        );
        _settle(second, 0, 0);
        bytes memory finalState = abi.encode(perp.feeFund(), perp.solvencyState());
        vm.revertToState(snapshot);
        _settle(second, 0, 0);
        _settle(first, 0, 0);
        assertEq(abi.encode(perp.feeFund(), perp.solvencyState()), finalState);
        assertEq(perp.feeFund().insurance, pendingFirst + pendingSecond);
    }

    function test_zeroCapacity_FullLiquidationRealizesLossBeforeFeeDebit() public {
        uint256 id = _taker(400_000);
        _outsideBand();
        skip(100 days);
        perp.touch();
        PositionPreview memory pv = perp.previewPosition(id);
        Position memory pos = perp.positions(id);
        uint128 total = perp.solvencyState().totalMargin;
        SwapResult memory sr =
            TakerActionExpected.swap(perp, -400_000, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, 0, 0, 0, 0);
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
        perp.liquidateTaker(id, users.liquidationFeeRecipient, 400_000);
        assertEq(perp.positionOwner(id), address(0));
        assertEq(perp.solvencyState().badDebt, deficit - covered);
        assertEq(perp.solvencyState().totalMargin, uint256(total) + covered - pv.pendingReserveUtil);
        assertEq(perp.feeFund().insurance, insurance - covered);
    }

    function test_zeroCapacity_BackstopCreditsRescueMarginBeforeFees() public {
        uint256 taker = _taker(400_000);
        _outsideBand();
        skip(100 days);
        perp.touch();
        PositionPreview memory preview = perp.previewPosition(taker);
        assertGt(preview.pendingReserveUtil, perp.solvencyState().totalMargin);
        vm.prank(users.backstopper);
        perp.backstopTaker(taker, uint128(preview.pendingUtil), users.backstopper, uint64(block.timestamp));
        assertEq(perp.feeFund().insurance, preview.pendingReserveUtil);
        assertEq(perp.positions(taker).margin, 10e6);
        assertEq(perp.previewPosition(taker).pendingReserveUtil, 0);
        assertEq(perp.accountedTvl(), USDC.balanceOf(address(perp)));
    }

    function test_partialAndFlip_SettleOldSideExactlyOnce() public {
        uint256 taker = _taker(400_000);
        _outsideBand();
        skip(1 hours);
        uint256 reserve = perp.previewPosition(taker).pendingReserveUtil;
        _settle(taker, 0, -100_000);
        assertEq(perp.feeFund().insurance, reserve);
        assertEq(perp.previewPosition(taker).pendingReserveUtil, 0);
        skip(1 hours);
        reserve += perp.previewPosition(taker).pendingReserveUtil;
        _settle(taker, 0, -400_000);
        assertEq(perp.feeFund().insurance, reserve);
        assertEq(perp.previewPosition(taker).pendingReserveUtil, 0);
        assertEq(perp.positions(taker).delta.amount0(), -100_000);
    }

    function test_overutilization_BothSidesConserveActualEarnings() public {
        uint256 long = _taker(400_000);
        uint256 short = _taker(-400_000);
        (,, uint256 amm,) = perp.poolState();
        _setBand(amm * 9998 / 10000, amm * 10002 / 10000);
        uint256 extra = _taker(1000);
        _settle(extra, 0, 1000);
        Capacity memory cap = perp.capacity();
        assertGt(cap.long, 0);
        assertGt(cap.short, 0);
        assertLt(cap.long, perp.openInterest().long);
        assertLt(cap.short, perp.openInterest().short);

        skip(1 hours);
        uint256[] memory ids = new uint256[](1);
        ids[0] = makerId;
        uint256 rewards = _assertOneHourRewards(ids);
        PositionPreview memory longPreview = perp.previewPosition(long);
        PositionPreview memory shortPreview = perp.previewPosition(short);
        PositionPreview memory extraPreview = perp.previewPosition(extra);
        uint256 charges = longPreview.pendingUtil + shortPreview.pendingUtil + extraPreview.pendingUtil;
        uint256 reserve =
            longPreview.pendingReserveUtil + shortPreview.pendingReserveUtil + extraPreview.pendingReserveUtil;
        assertGt(reserve, 0);
        assertLe(rewards + reserve, charges);
        assertLe(charges - rewards - reserve, 8);
        assertEq(perp.feeFund().insurance, 0);
        _settle(long, 0, 0);
        _settle(short, 0, 0);
        _settle(extra, 0, 0);
        assertEq(perp.feeFund().insurance, reserve);
        _assertPreviewAndVirtualState(makerId);
    }

    function test_zeroCapacity_DustReentryCannotClaimPastFees() public {
        uint256 taker = _taker(400_000);
        _outsideBand();
        skip(1 hours);
        uint256 reserve = perp.previewPosition(taker).pendingReserveUtil;
        uint256 dustMaker = _maker(39000, 39090, 100_000);
        assertEq(perp.previewPosition(dustMaker).pendingLpFees, 0);
        _wideBand();
        assertGt(perp.capacity().long, perp.openInterest().long);
        assertEq(perp.previewPosition(makerId).pendingLpFees, 0);
        assertEq(perp.previewPosition(dustMaker).pendingLpFees, 0);
        assertEq(perp.previewPosition(taker).pendingReserveUtil, reserve);
        uint256 chargesBefore = perp.previewPosition(taker).pendingUtil;
        skip(1 hours);
        uint256 newCharges = perp.previewPosition(taker).pendingUtil - chargesBefore;
        uint256 earned = perp.previewPosition(dustMaker).pendingLpFees;
        assertGt(earned, 0);
        assertLt(earned, newCharges / 1000);
        assertEq(perp.previewPosition(taker).pendingReserveUtil, reserve);
        _assertPreviewAndVirtualState(dustMaker);
    }

    function test_reentry_NewRangeHasSameWeightAsExistingRange() public {
        _taker(100_000);
        uint256 old = _maker(38820, 38970, 10_000_000);
        uint256 existing = _maker(39000, 39090, 10_000_000);
        skip(1 hours);
        assertGt(perp.previewPosition(old).pendingLpFees, 0);
        _setBand(494 * Q96 / 10, 506 * Q96 / 10);
        _adjustMaker(old, -10_000_000);
        assertEq(perp.positionOwner(old), address(0));
        uint256 reentered = _maker(39000, 39090, 10_000_000);
        _adjustMaker(existing, 0);
        assertEq(perp.previewPosition(reentered).pendingLpFees, 0);
        skip(1 hours);
        assertGt(perp.previewPosition(existing).pendingLpFees, 0);
        assertEq(perp.previewPosition(reentered).pendingLpFees, perp.previewPosition(existing).pendingLpFees);
        _assertPreviewAndVirtualState(reentered);
    }

    function test_fragmentation_DoesNotIncreaseCapacityOrRewards() public {
        _taker(100_000);
        _taker(-100_000);
        uint256 snapshot = vm.snapshotState();
        uint256 consolidated = _maker(38970, 39240, 10_000_000);
        Capacity memory cap = perp.capacity();
        skip(1 hours);
        uint256 consolidatedReward = perp.previewPosition(consolidated).pendingLpFees;
        uint256 baseReward = perp.previewPosition(makerId).pendingLpFees;
        vm.revertToState(snapshot);
        uint256 first = _maker(38970, 39240, 5_000_000);
        uint256 second = _maker(38970, 39240, 5_000_000);
        assertEq(abi.encode(perp.capacity()), abi.encode(cap));
        skip(1 hours);
        uint256 fragmentedReward =
            perp.previewPosition(first).pendingLpFees + perp.previewPosition(second).pendingLpFees;
        assertLe(fragmentedReward, consolidatedReward);
        assertApproxEqAbs(fragmentedReward, consolidatedReward, 1);
        assertEq(perp.previewPosition(makerId).pendingLpFees, baseReward);
    }

    function test_crossings_BothSidesPreserveCapacityWeightedEarnings() public {
        uint256[] memory ids = new uint256[](5);
        ids[0] = makerId;
        ids[1] = _maker(39030, 39060, 10_000_000);
        ids[2] = _maker(39090, 39120, 20_000_000);
        ids[3] = _maker(39150, 39180, 10_000_000);
        ids[4] = _maker(39210, 39240, 15_000_000);
        uint256 long = _taker(400_000);
        (int24 upperTick,,,) = perp.poolState();
        assertGt(upperTick, 39240);
        uint256 short = _taker(-600_000);
        (int24 lowerTick,,,) = perp.poolState();
        assertLt(lowerTick, 39060);
        _setBand(_price(38985), _price(39225));
        skip(1 hours);
        uint256 rewards = _assertOneHourRewards(ids);
        uint256 charges = perp.previewPosition(long).pendingUtil + perp.previewPosition(short).pendingUtil;
        uint256 reserves =
            perp.previewPosition(long).pendingReserveUtil + perp.previewPosition(short).pendingReserveUtil;
        assertLe(rewards + reserves, charges);
        assertLe(charges - rewards - reserves, 24);
        uint256[] memory earned = new uint256[](ids.length);
        for (uint256 i; i < ids.length; i++) {
            earned[i] = perp.previewPosition(ids[i]).pendingLpFees;
        }

        _wideBand();
        _settle(short, 0, 600_000);
        _settle(long, 0, -400_000);
        for (uint256 i; i < ids.length; i++) {
            assertEq(perp.previewPosition(ids[i]).pendingLpFees, earned[i]);
            _assertPreviewAndVirtualState(ids[i]);
        }
    }

    function test_epoch_OracleMoveAndParameterSandwichAreProspective() public {
        uint256 taker = _taker(100_000);
        PriceImpact newPriceImpact = new PriceImpact(users.owner, 0.01e18);
        vm.prank(address(governor));
        perp.setPriceImpactModule(newPriceImpact);
        skip(1 hours);
        uint256 earned = perp.previewPosition(makerId).pendingLpFees;
        updateBeacon(55 * Q96);
        assertEq(perp.previewPosition(makerId).pendingLpFees, earned);
        perp.touch();
        assertEq(perp.capacity().long, 0);
        assertEq(perp.previewPosition(makerId).pendingLpFees, earned);
        skip(1 hours);
        perp.touch();
        uint256 reserve = perp.previewPosition(taker).pendingReserveUtil;
        assertGt(reserve, 0);
        assertEq(perp.previewPosition(makerId).pendingLpFees, earned);
        vm.prank(users.owner);
        newPriceImpact.setPriceImpactBound(0.2e18);
        perp.touch();
        assertGt(perp.capacity().long, 0);
        skip(1 hours);
        assertGt(perp.previewPosition(makerId).pendingLpFees, earned);
        assertEq(perp.previewPosition(taker).pendingReserveUtil, reserve);
    }

    function test_partialLiquidation_SettlesOriginalSizeOnce() public {
        uint256 taker = _taker(400_000);
        _outsideBand();
        skip(11 hours + 30 minutes);
        uint256 reserve = perp.previewPosition(taker).pendingReserveUtil;
        assertGt(reserve, 0);
        vm.prank(users.liquidator);
        perp.liquidateTaker(taker, users.liquidationFeeRecipient, 200_000);
        assertEq(perp.positions(taker).delta.amount0(), 200_000);
        assertEq(perp.feeFund().insurance, reserve);
        assertEq(perp.previewPosition(taker).pendingReserveUtil, 0);
        skip(1 minutes);
        reserve += perp.previewPosition(taker).pendingReserveUtil;
        _settle(taker, 0, 0);
        assertEq(perp.feeFund().insurance, reserve);
        assertEq(perp.previewPosition(taker).pendingReserveUtil, 0);
    }

    function test_rewards_ConserveTakerPaymentsAndMatchPreview() public {
        perp = createPerp(modules);
        uint256[4] memory makers = [
            _openFundedMaker(38700, 39540, 335e6, 400e6),
            _openFundedMaker(36870, 38700, 200e6, 400e6),
            _openFundedMaker(39540, 40950, 200e6, 400e6),
            _openFundedMaker(45000, 45600, 50e6, 400e6)
        ];
        uint256[2] memory takers = [_openFundedTaker(50e6, 0.3e6), _openFundedTaker(50e6, -0.2e6)];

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

    function test_rewards_PreviewMatchesAccrualAcrossSwapsAndSettlement() public {
        perp = createPerp(modules);
        uint256[3] memory makers = [
            _openFundedMaker(38700, 39540, 335e6, 400e6),
            _openFundedMaker(36870, 38700, 200e6, 400e6),
            _openFundedMaker(39540, 40950, 200e6, 400e6)
        ];
        _openFundedTaker(50e6, 0.3e6);
        _openFundedTaker(50e6, -0.2e6);

        uint256 timestamp = block.timestamp;
        for (uint256 step; step < 6; ++step) {
            timestamp += 2 hours;
            vm.warp(timestamp);
            if (step % 2 == 1) {
                _openFundedTaker(50e6, step == 3 ? int256(-0.25e6) : int256(0.15e6));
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
            vm.prank(perp.positionOwner(makers[i]));
            perp.adjustMaker(makerMarginParams(makers[i], 0));
            assertEq(int256(uint256(perp.positions(makers[i]).margin)), preview.settledMargin, "settles the preview");
        }
    }

    function test_refresh_IndexMoveBeyondBandZeroesBothSides() public {
        Modules memory m = modules;
        m.pricing = new RealPricing(users.owner, 0.1e18);
        m.priceImpact = new PriceImpact(users.owner, 0.02e18);
        m.fees = deployFees();
        perp = createPerp(m);
        _openFundedMaker(38700, 39540, 3_350e6, 4_000e6);
        _openFundedTaker(50e6, 0.3e6);
        _openFundedTaker(50e6, -0.3e6);

        updateBeacon(INITIAL_INDEX * 1015 / 1000);
        perp.touch();
        assertGt(perp.capacity().long, 0);
        assertGt(perp.capacity().short, 0);
        updateBeacon(INITIAL_INDEX * 1025 / 1000);
        perp.touch();
        assertEq(abi.encode(perp.capacity()), abi.encode(Capacity(0, 0)));
    }

    function test_capacity_IgnoresCheapFarBelowRange() public {
        Modules memory m = modules;
        m.fees = deployFees();
        perp = createPerp(m);
        uint256 near = _openFundedMaker(38700, 39540, 335e6, 400e6);
        uint256 taker = _openFundedTaker(50e6, -0.7e6);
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

    function test_touchGas_BoundedByTicksInBand() public {
        Modules memory m = modules;
        m.priceImpact = new PriceImpact(users.owner, 0.1e18);
        perp = createPerp(m);
        _openFundedMaker(36870, 40950, 2_000e6, 4_000e6);
        _openFundedTaker(50e6, 0.3e6);
        _openFundedTaker(50e6, -0.3e6);
        for (uint256 i; i < 64; ++i) {
            int24 tickLower = int24(38100) + int24(int256(i)) * 30;
            if (tickLower >= 39090 && tickLower < 39150) continue;
            _openFundedMaker(tickLower, tickLower + 30, 1e6, 5e6);
        }
        vm.warp(block.timestamp + 1 hours);
        uint256 first = _coldTouchGas();
        uint256 sameBlock = _coldTouchGas();
        assertLt(sameBlock, first, "same-block touch skips reward distribution");
        assertLt(first, 3_000_000);
        assertLt(sameBlock, 1_000_000);
    }

    function test_reserve_WithdrawalSettlesReserveAndSocializesPayout() public {
        perp = createPerp(modules);
        openMaker1();
        openMaker2();
        openTaker1();
        openTaker2();
        moveIndexAndSettle(perp, INITIAL_INDEX * 1 / 2, 1 days);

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

    function test_refresh_ForwardsDistinctSpotsEmasAndMarkToBand() public {
        upgradeToPerpMock(perp);
        _taker(100_000);
        RealPricing pricing = new RealPricing(users.owner, 0.1e18);
        vm.prank(perp.governor());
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

    function _maker(int24 lower, int24 upper, uint128 liquidity) internal returns (uint256) {
        return openMaker(makerParams(users.maker1, 100e6, lower, upper, liquidity));
    }

    function _taker(int128 amount) internal returns (uint256) {
        return openTaker(takerParams(users.taker1, 10e6, amount, 0));
    }

    function _settle(uint256 id, int128 margin, int128 amount) internal {
        vm.prank(perp.positionOwner(id));
        perp.adjustTaker(
            AdjustTakerParams(id, margin, amount, amount > 0 ? type(uint256).max : 0, 0, false, EXPIRE_AFTER)
        );
    }

    function _adjustMaker(uint256 id, int128 liquidity) internal {
        vm.prank(perp.positionOwner(id));
        perp.adjustMaker(adjustMakerParams(id, 0, liquidity));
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

    function _assertPreviewAndVirtualState(uint256 id) internal {
        int256 settled = perp.previewPosition(id).settledMargin;
        _adjustMaker(id, 0);
        assertEq(int256(uint256(perp.positions(id).margin)), settled);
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

    function _openFarBelowRange() internal returns (uint256) {
        uint160 sqrtLower = TickMath.getSqrtPriceAtTick(MIN_TICK);
        uint160 sqrtUpper = TickMath.getSqrtPriceAtTick(MIN_TICK + TICK_SPACING);
        return _openFundedMaker(
            MIN_TICK,
            MIN_TICK + TICK_SPACING,
            LiquidityAmounts.getLiquidityForAmount1(sqrtLower, sqrtUpper, 5e6),
            uint128(MIN_OPENING_MARGIN)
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

    function _openFundedMaker(int24 tickLower, int24 tickUpper, uint128 liquidity, uint128 margin)
        internal
        returns (uint256 posId)
    {
        (posId,) = openFundedMaker(perp, margin, tickLower, tickUpper, liquidity);
    }

    function _openFundedTaker(uint128 margin, int256 perpDelta) internal returns (uint256 posId) {
        (posId,) = openFundedTaker(perp, margin, perpDelta);
    }
}
