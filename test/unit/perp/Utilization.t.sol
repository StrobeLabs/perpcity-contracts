// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "../../../src/Perp.sol";
import "../../../src/libraries/Structs.sol";
import "../../../src/libraries/Constants.sol";
import {PerpUtilizationLogic} from "../../../src/libraries/PerpUtilizationLogic.sol";
import {FlatFees} from "../../utils/PerpTestModules.sol";
import {UtilizationReference} from "../../utils/UtilizationReference.sol";
import {PriceImpact} from "../../../src/modules/PriceImpact.sol";
import {UtilizationBandMock, UtilizationZeroFunding, UtilizationIndexPricing} from "../../mocks/Utilization.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";

contract UtilizationTest is Base {
    using SafeTransferLib for address;
    using FixedPointMathLib for uint256;

    Perp internal perp;
    UtilizationBandMock internal band;
    uint256 internal makerId;

    function setUp() public override {
        super.setUp();
        band = new UtilizationBandMock();
        modules.priceImpact = band;
        modules.funding = new UtilizationZeroFunding();
        modules.pricing = new UtilizationIndexPricing();
        modules.fees = new FlatFees(0, 0, 0, uint64(WAD), uint64(WAD), 0);
        vm.prank(CORE_OWNER);
        PROTOCOL_FEE_MANAGER.setProtocolFee(0);
        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
            )
        );
        deal(USDC, address(this), 1_000_000e6);
        USDC.safeApprove(address(perp), type(uint256).max);
        makerId = _maker(MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, MAKER_1_LIQUIDITY);
    }

    function _maker(int24 lower, int24 upper, uint128 liquidity) internal returns (uint256) {
        return perp.openMaker(
            OpenMakerParams(
                address(this), 100e6, lower, upper, liquidity, type(uint256).max, type(uint256).max, EXPIRE_AFTER
            )
        );
    }

    function _taker(int128 amount) internal returns (uint256) {
        return perp.openTaker(
            OpenTakerParams(address(this), 10e6, amount, amount > 0 ? type(uint256).max : 0, 0, EXPIRE_AFTER)
        );
    }

    function _settle(uint256 id, int128 margin, int128 amount) internal {
        perp.adjustTaker(
            AdjustTakerParams(id, margin, amount, amount > 0 ? type(uint256).max : 0, 0, false, EXPIRE_AFTER)
        );
    }

    function _adjustMaker(uint256 id, int128 liquidity) internal {
        perp.adjustMaker(
            AdjustMakerParams(
                id,
                0,
                liquidity,
                liquidity > 0 ? type(uint256).max : 0,
                liquidity > 0 ? type(uint256).max : 0,
                EXPIRE_AFTER
            )
        );
    }

    function _outsideBand() internal {
        band.set((45 * Q192).sqrt(), (49 * Q192).sqrt());
        perp.touch();
        assertEq(perp.capacity().long, 0);
        assertEq(perp.capacity().short, 0);
    }

    function test_split_CapsMakerRewardsAtEligibleOpenInterest() public pure {
        (uint256 reward, uint256 reserveX96) = PerpUtilizationLogic.split(Q96 / 5, 100e6, 40e6);
        assertApproxEqAbs(reward, 8e6, 1);
        assertApproxEqAbs(reserveX96.fullMulDiv(100e6, Q96), 12e6, 1);
        (reward, reserveX96) = PerpUtilizationLogic.split(Q96, 100, 0);
        assertEq(reward, 0);
        assertEq(reserveX96, Q96);
        (reward, reserveX96) = PerpUtilizationLogic.split(Q96, 100, 200);
        assertEq(reward, 100);
        assertEq(reserveX96, 0);
    }

    function test_capacity_UsesStrictBandAndClosingDirection() public {
        (, uint160 price,,) = perp.poolState();
        band.set(TickMath.getSqrtPriceAtTick(39000), price);
        perp.touch();
        Capacity memory expected = makerCapacity(perp, perp.makerDetails(makerId));
        assertEq(perp.capacity().long, expected.long);
        assertGt(expected.long, 0);
        assertEq(perp.capacity().short, 0);

        band.set(price, TickMath.getSqrtPriceAtTick(39240));
        perp.touch();
        assertEq(perp.capacity().long, 0);
        assertGt(perp.capacity().short, 0);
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

    function _assertPreviewAndVirtualState(uint256 id) internal {
        PositionPreview memory preview = perp.previewPosition(id);
        (int24 tick, uint160 price, uint256 amm, uint128 liquidity) = perp.poolState();
        (uint128 longClose, uint128 shortClose) = perp.physicalCloseCapacity();
        FundingState memory funding = perp.fundingState();
        _adjustMaker(id, 0);
        assertEq(int256(uint256(perp.positions(id).margin)), preview.settledMargin);
        (int24 tickAfter, uint160 priceAfter, uint256 ammAfter, uint128 liquidityAfter) = perp.poolState();
        assertEq(tickAfter, tick);
        assertEq(priceAfter, price);
        assertEq(liquidityAfter, liquidity);
        assertEq(ammAfter, amm);
        (uint128 longAfter, uint128 shortAfter) = perp.physicalCloseCapacity();
        assertEq(longAfter, longClose);
        assertEq(shortAfter, shortClose);
        assertEq(abi.encode(perp.fundingState()), abi.encode(funding));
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
        _adjustMaker(second, -1_000_000);
        _adjustMaker(second, 1_000_000);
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
        band.set((51 * Q192).sqrt(), (55 * Q192).sqrt());
        perp.touch();
        uint256 taker = _taker(100_000);
        assertEq(perp.capacity().long, 0);
        _settle(taker, 0, 100_000);
        assertEq(perp.positions(taker).delta.amount0(), 200_000);
        (uint128 longClose,) = perp.physicalCloseCapacity();
        assertGe(longClose, perp.openInterest().long);
    }

    function test_virtualTraversal_HandlesEmptyGapAndInitializedBandBoundary() public {
        uint256 remote = _maker(36780, 36930, 10_000_000);
        band.set(TickMath.getSqrtPriceAtTick(36780), MAX_SQRT_PRICE_X96);
        perp.touch();
        _taker(100_000);
        skip(1 hours);
        assertGt(perp.previewPosition(remote).pendingLpFees, 0);
        _assertPreviewAndVirtualState(remote);
    }

    function test_band_ClampsBoundsAndHandlesEmptyIntervals() public {
        band.set(0, type(uint256).max);
        perp.touch();
        assertEq(perp.utilizationBand().lower, MIN_SQRT_PRICE_X96);
        assertEq(perp.utilizationBand().upper, MAX_SQRT_PRICE_X96);
        (, uint160 price,,) = perp.poolState();
        band.set(price, price);
        perp.touch();
        assertEq(abi.encode(perp.capacity()), abi.encode(Capacity(0, 0)));
        band.set(price + 1, price - 1);
        perp.touch();
        assertEq(abi.encode(perp.capacity()), abi.encode(Capacity(0, 0)));
    }

    function test_clippedBand_ExcludesRemoteMakerButPreservesPastEarnings() public {
        uint256 remote = _maker(38820, 38970, 10_000_000);
        _taker(100_000);
        skip(1 hours);
        uint256 earned = perp.previewPosition(remote).pendingLpFees;
        assertGt(earned, 0);
        band.set(TickMath.getSqrtPriceAtTick(39000), TickMath.getSqrtPriceAtTick(39300));
        perp.touch();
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
        uint256 taker = _taker(400_000);
        _outsideBand();
        skip(100 days);
        PositionPreview memory preview = perp.previewPosition(taker);
        assertGt(preview.pendingReserveUtil, perp.solvencyState().totalMargin);
        perp.liquidateTaker(taker, address(this), 400_000);
        assertEq(perp.positionOwner(taker), address(0));
        assertEq(perp.solvencyState().badDebt, 0);
        assertLe(perp.feeFund().insurance, 10e6);
        assertEq(perp.accountedTvl(), USDC.balanceOf(address(perp)));
    }

    function test_zeroCapacity_BackstopCreditsRescueMarginBeforeFees() public {
        uint256 taker = _taker(400_000);
        _outsideBand();
        skip(100 days);
        PositionPreview memory preview = perp.previewPosition(taker);
        assertGt(preview.pendingReserveUtil, perp.solvencyState().totalMargin);
        perp.backstopTaker(taker, uint128(preview.pendingUtil), address(this), uint64(block.timestamp));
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
        (, uint160 price,,) = perp.poolState();
        band.set(uint256(price) * 9999 / 10000, uint256(price) * 10001 / 10000);
        perp.touch();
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
        // This fixture charges 100% per day at $50: one hour costs 50 / 24 per perp.
        uint256 longReward = (totalLong >> 64).min(oi.long) * 50 / 24;
        uint256 shortReward = (totalShort >> 64).min(oi.short) * 50 / 24;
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

    function test_zeroCapacity_DustReentryCannotClaimPastFees() public {
        uint256 taker = _taker(400_000);
        _outsideBand();
        skip(1 hours);
        uint256 reserve = perp.previewPosition(taker).pendingReserveUtil;
        uint256 dustMaker = _maker(39000, 39090, 100_000);
        assertEq(perp.previewPosition(dustMaker).pendingLpFees, 0);
        band.set(MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96);
        perp.touch();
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
        band.set(TickMath.getSqrtPriceAtTick(39000), TickMath.getSqrtPriceAtTick(39450));
        perp.touch();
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
        band.set(TickMath.getSqrtPriceAtTick(38985), TickMath.getSqrtPriceAtTick(39225));
        perp.touch();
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

        band.set(MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96);
        perp.touch();
        _settle(short, 0, 600_000);
        _settle(long, 0, -400_000);
        for (uint256 i; i < ids.length; i++) {
            assertEq(perp.previewPosition(ids[i]).pendingLpFees, earned[i]);
            _assertPreviewAndVirtualState(ids[i]);
        }
    }

    function test_epoch_OracleMoveAndParameterSandwichAreProspective() public {
        uint256 taker = _taker(100_000);
        PriceImpact priceImpact = new PriceImpact(address(this), 0.01e18);
        vm.prank(address(marketGovernor));
        perp.setPriceImpactModule(priceImpact);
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
        priceImpact.setPriceImpactBound(0.2e18);
        perp.touch();
        assertGt(perp.capacity().long, 0);
        Cumulatives memory checkpoint = perp.cumulatives();
        perp.touch();
        assertEq(abi.encode(perp.cumulatives()), abi.encode(checkpoint));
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
        perp.liquidateTaker(taker, address(this), 200_000);
        assertEq(perp.positions(taker).delta.amount0(), 200_000);
        assertEq(perp.feeFund().insurance, reserve);
        assertEq(perp.previewPosition(taker).pendingReserveUtil, 0);
        skip(1 minutes);
        reserve += perp.previewPosition(taker).pendingReserveUtil;
        _settle(taker, 0, 0);
        assertEq(perp.feeFund().insurance, reserve);
        assertEq(perp.previewPosition(taker).pendingReserveUtil, 0);
    }

    function test_zeroCapacity_ShortLiquidationCoversLossBeforeDebit() public {
        uint256 taker = _taker(-400_000);
        band.set((51 * Q192).sqrt(), (55 * Q192).sqrt());
        perp.touch();
        skip(100 days);
        assertGt(perp.previewPosition(taker).pendingReserveUtil, perp.solvencyState().totalMargin);
        perp.liquidateTaker(taker, address(this), 400_000);
        assertEq(perp.positionOwner(taker), address(0));
        assertEq(perp.solvencyState().badDebt, 0);
        assertLe(perp.feeFund().insurance, 10e6);
        assertEq(perp.accountedTvl(), USDC.balanceOf(address(perp)));
    }
}
