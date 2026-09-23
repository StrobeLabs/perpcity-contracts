// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "src/Perp.sol";
import "src/libraries/Structs.sol";
import "src/libraries/Constants.sol";
import {PerpUtilizationLogic} from "src/libraries/PerpUtilizationLogic.sol";
import {UtilizationReference} from "../../utils/UtilizationReference.sol";
import {PriceImpact} from "src/modules/PriceImpact.sol";
import {Fees as RealFees} from "src/modules/Fees.sol";
import {Pricing as RealPricing} from "src/modules/Pricing.sol";
import {Funding} from "src/modules/Funding.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {Errors} from "src/libraries/Errors.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";

contract UtilizationTest is Base {
    using SafeTransferLib for address;
    using FixedPointMathLib for uint256;

    Perp internal perp;
    PriceImpact internal band;
    uint256 internal makerId;

    function setUp() public override {
        super.setUp();
        band = new PriceImpact(address(this), WIDE_BAND);
        modules.priceImpact = band;
        // Zero funding, mark pinned to the index, no swap or liquidation fees, and a utilization fee of
        // utilization x 100% per day.
        modules.funding = new Funding(address(this), 0, WAD);
        modules.pricing = new RealPricing(address(this), 0);
        modules.fees = new RealFees(address(this), 0, 0, RealFees.LpFeeConfig(0, 0, 1, 0, 1e6), 0.8e18, WAD, WAD, 0);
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

    uint256 internal constant WIDE_BAND = 0.99e18;

    /// @dev Production PriceImpact bounds the band symmetrically around the mark, and the pricing module pins the mark
    /// to the index, so the band [lower, upper] (prices, X96) is set by moving the index to its midpoint and the bound
    /// to its relative half-width.
    function _setBand(uint256 lower, uint256 upper) internal {
        updateBeacon((lower + upper) / 2);
        band.setPriceImpactBound((upper - lower).fullMulDiv(WAD, lower + upper));
        perp.touch();
    }

    /// @dev About $0.5 to $99.5 around the initial $50 mark.
    function _wideBand() internal {
        updateBeacon(INITIAL_INDEX);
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

    function test_capacity_SplitsStrictBandAtIndexRegardlessOfPoolPrice() public {
        _setBand(_price(39000), _price(39240));
        Capacity memory expected = makerCapacity(perp, perp.makerDetails(makerId));
        Capacity memory before = perp.capacity();
        assertApproxEqAbs(before.long, expected.long, 1);
        assertApproxEqAbs(before.short, expected.short, 1);
        assertGt(before.long, 0);
        assertGt(before.short, 0);

        (, uint160 sqrtBefore,,) = perp.poolState();
        _taker(0.1e6);
        (, uint160 sqrtAfter,,) = perp.poolState();
        assertGt(sqrtAfter, sqrtBefore, "the trade moved the pool price");
        assertApproxEqAbs(perp.capacity().long, before.long, 1, "long capacity unchanged by the trade");
        assertApproxEqAbs(perp.capacity().short, before.short, 1, "short capacity unchanged by the trade");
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

    function test_band_ClampsBoundsAndHandlesEmptyIntervals() public {
        band.setPriceImpactBound(0.5e18);
        updateBeacon(MAX_INDEX_X96);
        perp.touch();
        assertEq(perp.utilizationBand().upper, MAX_SQRT_PRICE_X96);
        updateBeacon(MIN_INDEX_X96);
        perp.touch();
        assertEq(perp.utilizationBand().lower, MIN_SQRT_PRICE_X96);

        updateBeacon(INITIAL_INDEX);
        band.setPriceImpactBound(0);
        perp.touch();
        assertEq(perp.utilizationBand().lower, perp.utilizationBand().upper);
        assertEq(abi.encode(perp.capacity()), abi.encode(Capacity(0, 0)));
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
        _setBand(51 * Q96, 55 * Q96);
        skip(100 days);
        assertGt(perp.previewPosition(taker).pendingReserveUtil, perp.solvencyState().totalMargin);
        perp.liquidateTaker(taker, address(this), 400_000);
        assertEq(perp.positionOwner(taker), address(0));
        assertEq(perp.solvencyState().badDebt, 0);
        assertLe(perp.feeFund().insurance, 10e6);
        assertEq(perp.accountedTvl(), USDC.balanceOf(address(perp)));
    }

    uint256 internal fundedNonce;
    uint256 internal constant DEPLOY_MAX_UTIL_FEE = 0.1e18;

    function test_rewards_ConserveTakerPaymentsAndMatchPreview() public {
        perp = _createMarket(_defaultModules(), "rewardConservation");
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
        perp = _createMarket(_defaultModules(), "rewardParity");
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
            perp.adjustMaker(AdjustMakerParams(makers[i], 0, 0, 0, 0, EXPIRE_AFTER));
            assertEq(int256(uint256(perp.positions(makers[i]).margin)), preview.settledMargin, "settles the preview");
        }
    }

    function test_refresh_IndexMoveBeyondBandZeroesBothSides() public {
        Modules memory m = _defaultModules();
        m.pricing = new RealPricing(address(this), 0.1e18);
        m.priceImpact = new PriceImpact(address(this), 0.02e18);
        m.fees = _deployFees();
        perp = _createMarket(m, "indexLeavesBand");
        _openFundedMaker(38700, 39540, 3_350e6, 4_000e6);
        uint256[2] memory takers = [_openFundedTaker(50e6, 0.3e6), _openFundedTaker(50e6, -0.3e6)];

        uint256 snapshot = vm.snapshotState();
        updateBeacon(INITIAL_INDEX * 1015 / 1000);
        perp.touch();
        assertGt(perp.capacity().long, 0);
        assertGt(perp.capacity().short, 0);
        assertLt(perp.rates().longUtilFeePerDay, DEPLOY_MAX_UTIL_FEE);
        uint256 paidInside = _utilOverOneHour(takers);
        vm.revertToState(snapshot);

        uint256[2] memory moves = [uint256(1025), 1050];
        for (uint256 i; i < 2; ++i) {
            snapshot = vm.snapshotState();
            updateBeacon(INITIAL_INDEX * moves[i] / 1000);
            perp.touch();
            assertEq(perp.capacity().long, 0);
            assertEq(perp.capacity().short, 0);
            assertEq(perp.rates().longUtilFeePerDay, DEPLOY_MAX_UTIL_FEE);
            assertEq(perp.rates().shortUtilFeePerDay, DEPLOY_MAX_UTIL_FEE);
            assertGt(_utilOverOneHour(takers), 20 * paidInside, "both sides pay the maximum rate");
            vm.revertToState(snapshot);
        }
    }

    function test_capacity_IgnoresCheapFarBelowRange() public {
        Modules memory m = _defaultModules();
        m.fees = _deployFees();
        perp = _createMarket(m, "cheapFarRange");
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

    function test_physicalCapacity_OutOfBandLiquidityLetsInBandMakerWithdraw() public {
        Modules memory m = _defaultModules();
        m.fees = _deployFees();
        perp = _createMarket(m, "strandedLong");
        uint256 below = _openFundedMaker(38700, 39540, 335e6, 400e6);
        _openFundedMaker(39540, 40080, 335e6, 400e6);
        uint256 longTaker = _openFundedTaker(50e6, 0.3e6);

        uint256 snapshot = vm.snapshotState();
        vm.prank(perp.positionOwner(below));
        vm.expectRevert(Errors.LongCloseCapacityExceeded.selector);
        perp.adjustMaker(AdjustMakerParams(below, 0, -int128(335e6), 0, 0, EXPIRE_AFTER));
        vm.revertToState(snapshot);

        _openFarBelowRange();
        vm.prank(perp.positionOwner(below));
        perp.adjustMaker(AdjustMakerParams(below, 0, -int128(335e6), 0, 0, EXPIRE_AFTER));
        assertEq(perp.capacity().long, 0);
        assertEq(perp.rates().longUtilFeePerDay, DEPLOY_MAX_UTIL_FEE);

        vm.prank(perp.positionOwner(longTaker));
        vm.expectRevert(Errors.PriceImpactTooHigh.selector);
        perp.adjustTaker(AdjustTakerParams(longTaker, 0, -0.3e6, 0, type(uint256).max, true, EXPIRE_AFTER));

        PositionPreview memory before = perp.previewPosition(longTaker);
        vm.warp(block.timestamp + 1 days);
        perp.touch();
        PositionPreview memory afterDay = perp.previewPosition(longTaker);
        uint256 paid = afterDay.pendingUtil - before.pendingUtil;
        // The fee accrues at the interval's opening mark; production pricing moves the mark during the day.
        assertApproxEqRel(paid, before.value / 10, 0.01e18, "10% of notional per day");
        assertApproxEqAbs(afterDay.pendingReserveUtil - before.pendingReserveUtil, paid, 1, "all to the reserve");
    }

    function test_touchGas_BoundedByTicksInBand() public {
        Modules memory m = _defaultModules();
        m.priceImpact = new PriceImpact(address(this), 0.1e18);
        perp = _createMarket(m, "touchGas");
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

    function _defaultModules() internal view returns (Modules memory) {
        return Modules({
            beacon: modules.beacon,
            fees: FEES,
            funding: FUNDING,
            marginRatios: MARGIN_RATIOS,
            priceImpact: PRICE_IMPACT,
            pricing: PRICING
        });
    }

    function _deployFees() internal returns (RealFees) {
        return new RealFees(
            address(this),
            100,
            1000,
            RealFees.LpFeeConfig({
                startFee: 5000,
                targetFee: 100,
                liquidityDecay: 15000000,
                volatilityScaler: 200000,
                maxFeeMultiplier: 1500000
            }),
            0.8e18,
            0.0125e18,
            0.45e18,
            5000
        );
    }

    function _createMarket(Modules memory m, bytes32 salt) internal returns (Perp) {
        return Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), m, EMA_WINDOW, LATENCY, salt, openWithdrawalConfig()
            )
        );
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

    function _utilOverOneHour(uint256[2] memory takers) internal returns (uint256) {
        (uint256 paidBefore,) = _takerUtil(takers);
        vm.warp(block.timestamp + 1 hours);
        perp.touch();
        (uint256 paidAfter,) = _takerUtil(takers);
        return paidAfter - paidBefore;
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
        address holder = address(uint160(0xA0A0000 + ++fundedNonce));
        deal(USDC, holder, margin);
        vm.startPrank(holder);
        USDC.safeApprove(address(perp), margin);
        posId = perp.openMaker(
            OpenMakerParams(holder, margin, tickLower, tickUpper, liquidity, MAX_AMT0_IN, MAX_AMT1_IN, EXPIRE_AFTER)
        );
        vm.stopPrank();
    }

    function _openFundedTaker(uint128 margin, int256 perpDelta) internal returns (uint256 posId) {
        address holder = address(uint160(0xB0B0000 + ++fundedNonce));
        deal(USDC, holder, margin);
        vm.startPrank(holder);
        USDC.safeApprove(address(perp), margin);
        posId = perp.openTaker(
            OpenTakerParams(
                holder, margin, perpDelta, perpDelta > 0 ? type(uint256).max : 0, type(uint256).max, EXPIRE_AFTER
            )
        );
        vm.stopPrank();
    }

    int24 internal constant HONEST_UPPER_TICK = 39240;
    int24 internal constant CAPTURE_UPPER_TICK = 39300;

    function test_capacity_PushCannotHandShortRateToAttacker() public {
        (int256 attackerPnl,, uint64 feeBefore, uint64 feeAfter) = _captureAttempt("captureSymmetric", false);
        assertLe(feeAfter, feeBefore, "buying through honest depth must not raise the short rate");
        assertLt(attackerPnl, 0, "the push is pure cost");
    }

    function test_capacity_ScarceShortDepthRewardsAddedLiquidityNotThePush() public {
        (, uint256 shortPaid, uint64 feeBefore, uint64 feeAfter) = _captureAttempt("captureSkewed", true);
        assertEq(feeBefore, DEPLOY_MAX_UTIL_FEE, "short depth near the index was already scarce");
        assertLt(feeAfter, feeBefore, "the added range lowers the short rate");
        assertLt(shortPaid, 10_113_555, "shorts pay less than at the maximum rate");
    }

    function test_refresh_SkipsWalkWhilePoolIsOutsideBand() public {
        Modules memory m = _defaultModules();
        m.pricing = new RealPricing(address(this), 0.02e18);
        m.priceImpact = new PriceImpact(address(this), 0.02e18);
        perp = _createMarket(m, "dislocationGas");
        _openFundedMaker(36870, 40950, 2e9, 100_000e6);
        _openFundedTaker(50e6, 0.3e6);
        updateBeacon(INITIAL_INDEX * 13 / 10);
        perp.touch();
        uint256 timestamp = block.timestamp + 1 minutes;
        vm.warp(timestamp);
        uint256 empty = _coldTouchGas();
        for (uint256 i; i < 80; ++i) {
            int24 tickLower = int24(39300) + int24(int256(i)) * 60;
            _openFundedMaker(tickLower, tickLower + 30, 1e6, 5e6);
        }
        vm.warp(timestamp + 1 minutes);
        assertLe(_coldTouchGas(), empty + 50_000, "ticks stuffed between the pool and the band cost nothing");
    }

    function _captureAttempt(bytes32 salt, bool skewed)
        internal
        returns (int256 attackerPnl, uint256 shortPaid, uint64 feeBefore, uint64 feeAfter)
    {
        Modules memory m = _defaultModules();
        m.fees = _deployFees();
        m.funding = new Funding(address(this), 0.05e18, 1e18);
        m.priceImpact = new PriceImpact(address(this), 0.02e18);
        m.pricing = new RealPricing(address(this), 0.02e18);
        perp = _createMarket(m, salt);
        if (skewed) {
            _openFundedMaker(38700, 39120, 5e9, 1_000_000e6);
            _openFundedMaker(39120, HONEST_UPPER_TICK, 2e8, 1_000_000e6);
        } else {
            _openFundedMaker(38910, HONEST_UPPER_TICK, 5e9, 1_000_000e6);
        }
        uint256 shortTaker = _openFundedTaker(200e6, -2e6);
        feeBefore = perp.rates().shortUtilFeePerDay;

        address attacker = makeAddr("captureAttacker");
        deal(USDC, attacker, 1_000_000e6);
        uint256 start = USDC.balanceOf(attacker);
        uint160 sqrtLower = TickMath.getSqrtPriceAtTick(HONEST_UPPER_TICK);
        uint160 sqrtUpper = TickMath.getSqrtPriceAtTick(CAPTURE_UPPER_TICK);
        vm.startPrank(attacker);
        USDC.safeApprove(address(perp), type(uint256).max);
        uint256 range = perp.openMaker(
            OpenMakerParams(
                attacker,
                200_000e6,
                HONEST_UPPER_TICK,
                CAPTURE_UPPER_TICK,
                LiquidityAmounts.getLiquidityForAmount0(sqrtLower, sqrtUpper, perp.openInterest().short),
                MAX_AMT0_IN,
                MAX_AMT1_IN,
                EXPIRE_AFTER
            )
        );
        (, uint160 sqrtPrice,, uint128 liquidity) = perp.poolState();
        uint160 split = TickMath.getSqrtPriceAtTick(39120);
        uint256 push = skewed && sqrtPrice < split
            ? SqrtPriceMath.getAmount0Delta(sqrtPrice, split, liquidity, false)
                + SqrtPriceMath.getAmount0Delta(split, sqrtLower, 2e8, false)
            : SqrtPriceMath.getAmount0Delta(sqrtPrice, sqrtLower, liquidity, false);
        uint256 long = perp.openTaker(
            OpenTakerParams(attacker, 200_000e6, int256(push), type(uint256).max, type(uint256).max, EXPIRE_AFTER)
        );
        vm.stopPrank();
        (int24 tick,,,) = perp.poolState();
        assertEq(tick, HONEST_UPPER_TICK, "push lands on the attacker range");
        feeAfter = perp.rates().shortUtilFeePerDay;

        uint256 paidBefore = perp.previewPosition(shortTaker).pendingUtil;
        uint256 timestamp = block.timestamp;
        for (uint256 h; h < 24; ++h) {
            timestamp += 1 hours;
            vm.warp(timestamp);
            perp.touch();
        }
        shortPaid = perp.previewPosition(shortTaker).pendingUtil - paidBefore;

        vm.startPrank(attacker);
        perp.adjustTaker(AdjustTakerParams(long, 0, -int256(push), 0, type(uint256).max, true, EXPIRE_AFTER));
        perp.adjustMaker(AdjustMakerParams(range, 0, -int128(perp.makerDetails(range).liquidity), 0, 0, EXPIRE_AFTER));
        if (perp.positionOwner(range) != address(0)) {
            int128 dust = perp.positions(range).delta.amount0();
            perp.adjustTaker(
                AdjustTakerParams(
                    range, 0, -int256(dust), dust < 0 ? type(uint256).max : 0, type(uint256).max, true, EXPIRE_AFTER
                )
            );
        }
        vm.stopPrank();
        attackerPnl = int256(USDC.balanceOf(attacker)) - int256(start);
    }
}
