// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/src/utils/FixedPointMathLib.sol";
import { IPerp } from "src/interfaces/IPerp.sol";
import { MAX_SQRT_PRICE_X96, MIN_SQRT_PRICE_X96, ONE_DAY, Q128, Q192, Q96, WAD } from "src/libraries/Constants.sol";
import { Errors } from "src/libraries/Errors.sol";
import { SignedFixedPointMathLib } from "src/libraries/SignedFixedPointMathLib.sol";
import {
    Capacity,
    Cumulatives,
    FundingState,
    IBeacon,
    IFunding,
    Modules,
    OpenInterest,
    OpenTakerParams,
    PositionPreview,
    PricePair,
    Rates,
    UtilizationBand
} from "src/libraries/Structs.sol";
import { PriceImpact } from "src/modules/PriceImpact.sol";
import { Pricing } from "src/modules/Pricing.sol";
import { Base } from "./../../Base.sol";
import { FixedBeacon, ToggleBeacon, RevertingBeacon } from "./../../mocks/Beacon.sol";
import { AccrualFees } from "./../../mocks/Fees.sol";
import { IndexAndEmaFunding, MarkFunding, SettableFunding } from "./../../mocks/Funding.sol";
import { SettableMarginRatios } from "./../../mocks/MarginRatios.sol";
import { TakerActionExpected } from "./../../utils/TakerActionExpected.sol";
import { UtilizationReference } from "./../../utils/UtilizationReference.sol";

/// @dev Accrue runs in openMaker, adjustMaker, moveMaker, liquidateMaker, backstopMaker, openTaker,
/// adjustTaker, liquidateTaker, backstopTaker, touch, setBeacon, setEmaWindow and the five module setters.
/// Funding, cumulatives, rates and EMA refresh effects are tested here; utilization allocation lives in Utilization.
/// Entry-point tests assert settlement and their own writes without repeating these effects.
contract AccrueTest is Base {
    using FixedPointMathLib for uint256;
    using SignedFixedPointMathLib for int256;

    struct TouchExpected {
        Cumulatives cumls;
        Rates rates;
        PricePair emas;
        UtilizationBand band;
        Capacity capacity;
        OpenInterest oi;
        uint256 longReward;
        uint256 shortReward;
        uint256 longReserve;
        uint256 shortReserve;
        uint256 index;
    }

    // funding rate and long/short utilization fee rates (per day, WAD) the accrual fixtures cache
    int88 internal constant FUNDING_RATE = 1e18;
    uint64 internal constant LONG_UTIL_FEE = 0.01e18;
    uint64 internal constant SHORT_UTIL_FEE = 0.02e18;

    SettableFunding internal fixedFunding;
    AccrualFees internal fixedFees;

    function setUp() public override {
        super.setUp();
        fixedFunding = new SettableFunding();
        fixedFees = new AccrualFees();
        vm.label(address(fixedFunding), "fixedFunding");
        vm.label(address(fixedFees), "fixedFees");
        Modules memory m = modules;
        m.funding = fixedFunding;
        m.fees = fixedFees;
        perp = createPerp(m);
        perp.touch();
    }

    // Happy paths

    function test_accrue_SameTimestampPreservesCumulativesAndEmas() public {
        Cumulatives memory before = perp.cumulatives();
        PricePair memory emas = perp.emas();
        updateBeacon(INITIAL_INDEX * 2);
        vm.expectEmit(false, false, false, false, address(perp), 0);
        emit IPerp.CumulativesAccrued(before);
        _assertTouch(0, 0);
        assertEq(perp.cumulatives(), before);
        assertEq(perp.emas(), emas);
    }

    function test_accrue_ElapsedWithZeroRatesEmitsUnchangedCumulatives() public {
        _assertTouch(1 days, 0);
    }

    function test_accrue_CachesFundingProspectivelyForBothSigns() public {
        _openMaker1AndTakers();
        fixedFees.setRates(LONG_UTIL_FEE, SHORT_UTIL_FEE);
        fixedFunding.setRate(FUNDING_RATE);
        perp.touch();
        fixedFunding.setRate(-FUNDING_RATE);
        _assertTouch(1 days, -FUNDING_RATE);
        assertNotEq(perp.cumulatives().fundingCorrectionX128, 0);
        fixedFunding.setRate(FUNDING_RATE);
        _assertTouch(1 days, FUNDING_RATE);
    }

    function test_accrue_LongUtilizationOnly() public {
        _openMaker1AndTakers();
        fixedFees.setRates(1e18, 0);
        perp.touch();
        _assertTouch(1 days, 0);
    }

    function test_accrue_ShortUtilizationOnly() public {
        _openMaker1AndTakers();
        fixedFees.setRates(0, 1e18);
        perp.touch();
        _assertTouch(1 days, 0);
    }

    function test_accrue_UsesCachedMarkForElapsedUtilization() public {
        fixedFees.setRates(1e18, 1e18);
        perp.touch();
        uint256 oldMark = perp.rates().lastMark;
        updateBeacon(INITIAL_INDEX * 2);
        _assertTouch(1 days, 0);
        assertEq(perp.cumulatives().longUtilPaymentsX96, oldMark);
        uint256 newMark = perp.rates().lastMark;
        _assertTouch(1 days, 0);
        assertEq(perp.cumulatives().longUtilPaymentsX96, oldMark + newMark);
    }

    function test_accrue_BlendsEmasOverElapsedTime() public {
        openMaker1();
        openTaker1();
        updateBeacon(INITIAL_INDEX * 3 / 2);
        _assertTouch(EMA_WINDOW, 0);
    }

    function test_accrue_ZeroCapacityAccruesEntirePaymentToReserve() public {
        _openMaker1AndTakers();
        fixedFees.setRates(LONG_UTIL_FEE, SHORT_UTIL_FEE);
        updateBeacon(INITIAL_INDEX * 2);
        perp.touch();
        assertEq(perp.capacity(), Capacity(0, 0));
        _assertTouch(1 days, 0);
        assertEq(perp.cumulatives().longReserveUtilPaymentsX96, perp.cumulatives().longUtilPaymentsX96);
        assertEq(perp.cumulatives().shortReserveUtilPaymentsX96, perp.cumulatives().shortUtilPaymentsX96);
    }

    function test_refresh_MarginOnlyRecomputesChangedBand() public {
        openMaker1();
        updateBeacon(INITIAL_INDEX * 101 / 100);
        skip(EMA_WINDOW);
        uint256 snapshot = vm.snapshotState();
        perp.touch();
        Capacity memory cap = perp.capacity();
        UtilizationBand memory band = perp.utilizationBand();
        vm.revertToState(snapshot);
        vm.expectEmit(address(perp));
        emit IPerp.CapacityUpdated(cap);
        vm.prank(users.maker1);
        perp.adjustMaker(makerMarginParams(posIds.maker1, 0));
        assertEq(perp.capacity(), cap);
        assertEq(perp.utilizationBand(), band);
    }

    function test_refresh_MarginOnlyReusesUnchangedBand() public {
        openMaker1();
        Capacity memory cap = perp.capacity();
        vm.expectEmit(address(perp));
        emit IPerp.CapacityUpdated(cap);
        vm.prank(users.maker1);
        perp.adjustMaker(makerMarginParams(posIds.maker1, 0));
        assertEq(perp.capacity(), cap);
    }

    function test_accrue_RefreshesEmasBeforeTheActionChangesPoolPrice() public {
        openMaker1();
        (,, uint256 beforePrice,) = perp.poolState();
        skip(30 days);
        OpenTakerParams memory params = taker1Params();
        params.deadline = uint64(block.timestamp);
        uint160 sqrtAfter = TakerActionExpected.sqrtPriceAfter(perp, params.perpDelta);
        uint256 priceAfter = uint256(sqrtAfter).fullMulDiv(sqrtAfter, Q96);
        uint256 mark = perp.modules().pricing.fairPrice(priceAfter, INITIAL_INDEX, beforePrice, INITIAL_INDEX);
        PricePair memory emas = PricePair(uint128(beforePrice), uint128(INITIAL_INDEX));
        vm.expectEmit(address(perp));
        emit IPerp.RatesAndEmasRefreshed(Rates(0, 0, 0, uint40(block.timestamp), mark), uint128(INITIAL_INDEX), emas);
        vm.prank(users.taker1);
        perp.openTaker(params);
        assertEq(perp.emas(), emas);
    }

    function test_setFundingModule_AccruesOutgoingCachedRates() public {
        _prepareSetterAccrual();
        SettableFunding next = new SettableFunding();
        next.setRate(-FUNDING_RATE);
        _assertAccrual(1 hours, -FUNDING_RATE, abi.encodeCall(perp.setFundingModule, (next)));
        assertEq(address(perp.modules().funding), address(next));
    }

    function test_setFeesModule_AccruesOutgoingCachedRates() public {
        _prepareSetterAccrual();
        AccrualFees next = new AccrualFees();
        next.setRates(0.03e18, 0.04e18);
        // the refreshed rates come from the incoming module
        fixedFees = next;
        _assertAccrual(1 hours, FUNDING_RATE, abi.encodeCall(perp.setFeesModule, (next)));
        assertEq(address(perp.modules().fees), address(next));
    }

    function test_setPricingModule_AccruesOutgoingCachedRates() public {
        _prepareSetterAccrual();
        Pricing next = new Pricing(users.owner, 0);
        Modules memory incoming = perp.modules();
        incoming.pricing = next;
        TouchExpected memory e = _expectAccrual(1 hours, FUNDING_RATE, incoming);
        _assertPendingEconomics();
        (,, uint256 amm,) = perp.poolState();
        uint256 outgoingMark = perp.modules().pricing.fairPrice(amm, e.index, e.emas.ammPrice, e.emas.index);
        assertNotEq(outgoingMark, e.rates.lastMark, "incoming pricing must change the mark");
        _applyAccrual(abi.encodeCall(perp.setPricingModule, (next)), e);
        assertEq(address(perp.modules().pricing), address(next));
        assertEq(perp.rates().lastMark, e.index, "zero premium applies at the boundary");
        _assertTouch(2 hours, FUNDING_RATE);
        assertEq(perp.rates().lastMark, e.index, "next interval remains pinned to the index");
    }

    function test_setPriceImpactModule_AccruesOutgoingCachedRates() public {
        _prepareSetterAccrual();
        Capacity memory oldCapacity = perp.capacity();
        PriceImpact next = new PriceImpact(users.owner, 0);
        Modules memory incoming = perp.modules();
        incoming.priceImpact = next;
        TouchExpected memory e = _expectAccrual(1 hours, FUNDING_RATE, incoming);
        _assertPendingEconomics();
        assertGt(uint256(oldCapacity.long) + oldCapacity.short, 0, "outgoing band allocates maker rewards");
        _applyAccrual(abi.encodeCall(perp.setPriceImpactModule, (next)), e);
        assertEq(address(perp.modules().priceImpact), address(next));
        assertEq(perp.capacity(), Capacity(0, 0), "incoming strict band removes capacity");
        uint256 makerFees = perp.previewPosition(posIds.maker1).pendingLpFees;
        _assertTouch(2 hours, FUNDING_RATE);
        assertEq(perp.previewPosition(posIds.maker1).pendingLpFees, makerFees, "new interval pays reserve only");
        assertGt(perp.cumulatives().longReserveUtilPaymentsX96, 0);
        assertGt(perp.cumulatives().shortReserveUtilPaymentsX96, 0);
    }

    function test_setMarginRatiosModule_AccruesOutgoingCachedRates() public {
        _prepareSetterAccrual();
        SettableMarginRatios next = new SettableMarginRatios();
        _assertAccrual(1 hours, FUNDING_RATE, abi.encodeCall(perp.setMarginRatiosModule, (next)));
        assertEq(address(perp.modules().marginRatios), address(next));
    }

    function test_setEmaWindow_PreservesPendingEconomicsAndUsesNewWindowProspectively() public {
        _prepareSetterAccrual();
        _assertAccrual(1 hours, FUNDING_RATE, abi.encodeCall(perp.setEmaWindow, (uint24(2 * EMA_WINDOW))));
        assertEq(perp.emaWindow(), 2 * EMA_WINDOW);
        _assertTouch(2 hours, FUNDING_RATE);
    }

    function test_configurationBoundary_PropagatesRefreshAndIncomingBeaconFailures() public {
        _prepareSetterAccrual();
        skip(1 hours);
        _assertPendingEconomics();
        SettableFunding nextFunding = new SettableFunding();
        bytes[] memory calls = new bytes[](7);
        calls[0] = abi.encodeCall(perp.setFeesModule, (new AccrualFees()));
        calls[1] = abi.encodeCall(perp.setFundingModule, (nextFunding));
        calls[2] = abi.encodeCall(perp.setMarginRatiosModule, (new SettableMarginRatios()));
        calls[3] = abi.encodeCall(perp.setPriceImpactModule, (new PriceImpact(users.owner, 0)));
        calls[4] = abi.encodeCall(perp.setPricingModule, (new Pricing(users.owner, 0)));
        calls[5] = abi.encodeCall(perp.setEmaWindow, (uint24(2 * EMA_WINDOW)));
        calls[6] = abi.encodeCall(perp.setBeacon, (new FixedBeacon(NEW_BEACON_INDEX)));
        bytes memory failure = abi.encodeWithSignature("RefreshFailed()");
        for (uint256 i; i < calls.length; ++i) {
            address funding = i == 1 ? address(nextFunding) : address(fixedFunding);
            vm.mockCallRevert(funding, abi.encodeWithSelector(IFunding.funding.selector), failure);
            vm.prank(i == 5 ? users.perpOwner : address(governor));
            (bool ok, bytes memory revertData) = address(perp).call(calls[i]);
            assertFalse(ok, "late refresh failure must propagate");
            assertEq(revertData, failure, "the intended refresh failure is reached");
            vm.clearMockedCalls();
        }

        RevertingBeacon unreadable = new RevertingBeacon();
        vm.prank(address(governor));
        (bool incomingOk, bytes memory incomingError) = address(perp).call(abi.encodeCall(perp.setBeacon, (unreadable)));
        assertFalse(incomingOk, "incoming beacon validation must fail");
        assertEq(incomingError, abi.encodeWithSelector(Errors.BeaconIndexUnreadable.selector));
    }

    // Helpers

    function _openMaker1AndTakers() internal {
        openMaker1();
        openTaker1();
        openTaker2();
    }

    /// @dev Asserts the accrual and refresh a `touch` after `elapsed` performs.
    function _assertTouch(uint256 elapsed, int88 nextFunding) internal {
        _assertAccrual(elapsed, nextFunding, "");
    }

    /// @dev Asserts the accrual and refresh after `elapsed` of the governor-only `setterCall`, or of a `touch` when it
    /// is empty, with `nextFunding` as the refreshed funding rate.
    function _assertAccrual(uint256 elapsed, int88 nextFunding, bytes memory setterCall) internal {
        TouchExpected memory e = _expectAccrual(elapsed, nextFunding, perp.modules());
        _applyAccrual(setterCall, e);
    }

    function _applyAccrual(bytes memory setterCall, TouchExpected memory e) internal {
        bytes32 history = _positionHistory();
        bytes32 pending = _pendingEconomics();
        if (setterCall.length == 0) {
            perp.touch();
        } else {
            vm.prank(bytes4(setterCall) == perp.setEmaWindow.selector ? users.perpOwner : address(governor));
            (bool ok, bytes memory revertData) = address(perp).call(setterCall);
            if (!ok) {
                assembly ("memory-safe") { revert(add(revertData, 32), mload(revertData)) }
            }
        }
        assertEq(perp.cumulatives(), e.cumls);
        assertEq(perp.rates(), e.rates);
        assertEq(perp.emas(), e.emas);
        assertEq(perp.utilizationBand(), e.band);
        assertEq(perp.capacity(), e.capacity);
        assertEq(_positionHistory(), history, "refresh cannot reset position checkpoints or earned history");
        assertEq(_pendingEconomics(), pending, "previewed obligations survive the boundary exactly");
    }

    /// @dev Computes the accrual and refresh after `elapsed`, warps there, and expects the events of the next call.
    // Keep the related settlement cases together in this test helper.
    // solhint-disable-next-line code-complexity
    function _expectAccrual(
        uint256 elapsed,
        int88 nextFunding,
        Modules memory incoming
    )
        internal
        returns (TouchExpected memory e)
    {
        e.cumls = perp.cumulatives();
        e.emas = perp.emas();
        e.oi = perp.openInterest();
        Capacity memory cap = perp.capacity();
        FundingState memory fs = perp.fundingState();
        (, uint160 sqrtPrice, uint256 amm,) = perp.poolState();
        (e.index,) = perp.modules().beacon.index();
        (uint256 longFee, uint256 shortFee) = _accrueFundingAndFees(e, fs, elapsed, sqrtPrice);
        if (e.oi.long != 0) {
            if (cap.long == 0) {
                e.cumls.longReserveUtilPaymentsX96 += longFee;
                e.longReserve = longFee.fullMulDiv(e.oi.long, Q96);
            } else {
                assertLe(e.oi.long, cap.long);
                e.longReward = longFee.fullMulDiv(e.oi.long, Q96);
            }
        }
        if (e.oi.short != 0) {
            if (cap.short == 0) {
                e.cumls.shortReserveUtilPaymentsX96 += shortFee;
                e.shortReserve = shortFee.fullMulDiv(e.oi.short, Q96);
            } else {
                assertLe(e.oi.short, cap.short);
                e.shortReward = shortFee.fullMulDiv(e.oi.short, Q96);
            }
        }
        if (fs.makerLiquidity != 0) {
            e.cumls.lpFeeGrowthGlobalX128 += e.longReward.fullMulDiv(Q128, fs.makerLiquidity)
            + e.shortReward.fullMulDiv(Q128, fs.makerLiquidity);
        }
        if (elapsed != 0) {
            uint256 alpha = uint256(FixedPointMathLib.expWad(-int256(elapsed.divWad(perp.emaWindow()))));
            e.emas.ammPrice = uint128((e.emas.ammPrice * alpha + amm * (WAD - alpha)) / WAD);
            e.emas.index = uint128((e.emas.index * alpha + e.index * (WAD - alpha)) / WAD);
        }
        _expectRefresh(e, incoming, elapsed, nextFunding, amm, sqrtPrice);
        vm.warp(vm.getBlockTimestamp() + elapsed);
        if (elapsed != 0) {
            if (longFee != 0 || shortFee != 0) _expectUtilizationAccrued(e, cap);
            vm.expectEmit(address(perp));
            emit IPerp.CumulativesAccrued(e.cumls);
        }
        vm.expectEmit(address(perp));
        emit IPerp.CapacityUpdated(e.capacity);
        vm.expectEmit(address(perp));
        emit IPerp.RatesAndEmasRefreshed(e.rates, uint128(e.index), e.emas);
    }

    /// @dev Adds the funding and utilization fees that accrue over `elapsed` at the cached rates to `e.cumls`.
    function _accrueFundingAndFees(
        TouchExpected memory e,
        FundingState memory fs,
        uint256 elapsed,
        uint160 sqrtPrice
    )
        internal
        view
        returns (uint256 longFee, uint256 shortFee)
    {
        Rates memory cached = perp.rates();
        uint256 dtDays = elapsed.fullMulDiv(Q96, ONE_DAY);
        int256 funding = int256(cached.fundingPerDay).sFullMulDiv(int256(dtDays), WAD, false);
        e.cumls.fundingX96 += funding;
        e.cumls.fundingDivSqrtPX192 += funding * int256(Q192 / sqrtPrice);
        if (fs.makerLiquidity != 0) e.cumls.fundingCorrectionX128 += _fundingCorrectionX128(fs, funding);
        uint256 markedDays = dtDays.fullMulDiv(cached.lastMark, Q96);
        longFee = markedDays.mulWad(cached.longUtilFeePerDay);
        shortFee = markedDays.mulWad(cached.shortUtilFeePerDay);
        e.cumls.longUtilPaymentsX96 += longFee;
        e.cumls.shortUtilPaymentsX96 += shortFee;
    }

    /// @dev Returns the funding correction per unit of liquidity for the makers' net position in `fs`.
    function _fundingCorrectionX128(FundingState memory fs, int256 funding) internal pure returns (int256) {
        return
            (-(fs.baseX96 + fs.inventoryX96))
                .sFullMulDiv(funding, 1 << 64, true)
                .sFullMulDiv(1, fs.makerLiquidity, true);
    }

    /// @dev Computes the rates, band and maker 1 capacity expected after `elapsed` and stores them in `e`.
    /// Uses the index and EMAs in `e` and the pool prices `amm` and `sqrtPrice`.
    function _expectRefresh(
        TouchExpected memory e,
        Modules memory incoming,
        uint256 elapsed,
        int88 nextFunding,
        uint256 amm,
        uint160 sqrtPrice
    )
        internal
        view
    {
        uint256 mark = incoming.pricing.fairPrice(amm, e.index, e.emas.ammPrice, e.emas.index);
        e.rates = Rates(
            nextFunding, fixedFees.longRate(), fixedFees.shortRate(), uint40(vm.getBlockTimestamp() + elapsed), mark
        );
        (uint256 lower, uint256 upper) =
            incoming.priceImpact.sqrtPriceBounds(amm, e.index, e.emas.ammPrice, e.emas.index, mark);
        e.band = UtilizationBand(
            uint128(lower.max(MIN_SQRT_PRICE_X96).min(MAX_SQRT_PRICE_X96)),
            uint128(upper.max(MIN_SQRT_PRICE_X96).min(MAX_SQRT_PRICE_X96))
        );
        if (posIds.maker1 != 0) {
            (uint256 longX64, uint256 shortX64) =
                UtilizationReference.capacityX64(perp.makerDetails(posIds.maker1), sqrtPrice, e.band);
            e.capacity = Capacity(uint128(longX64 >> 64), uint128(shortX64 >> 64));
        }
    }

    /// @dev Expects the next call to emit the utilization accrual of `e`, over the capacity `cap` cached before it.
    function _expectUtilizationAccrued(TouchExpected memory e, Capacity memory cap) internal {
        vm.expectEmit(address(perp));
        emit IPerp.UtilizationAccrued(
            e.oi.long,
            e.oi.short,
            cap.long,
            cap.short,
            e.longReward,
            e.shortReward,
            e.longReserve,
            e.shortReserve
        );
    }

    function _assertPendingEconomics() internal view {
        PositionPreview memory maker = perp.previewPosition(posIds.maker1);
        PositionPreview memory long = perp.previewPosition(posIds.taker1);
        PositionPreview memory short = perp.previewPosition(posIds.taker2);
        assertGt(maker.pendingLpFees, 0, "maker has outgoing interval earnings");
        assertGt(long.pendingUtil, 0, "long has outgoing interval utilization");
        assertGt(short.pendingUtil, long.pendingUtil, "short has distinguishable outgoing utilization");
        assertNotEq(long.pendingFunding, 0, "funding is pending at the boundary");
    }

    function _prepareSetterAccrual() internal {
        _openMaker1AndTakers();
        updateBeacon(INITIAL_INDEX * 99 / 100);
        _assertTouch(EMA_WINDOW, 0);
        assertNotEq(perp.rates().lastMark, INITIAL_INDEX * 99 / 100, "prepare a nonzero EMA premium");
        fixedFunding.setRate(FUNDING_RATE);
        fixedFees.setRates(LONG_UTIL_FEE, SHORT_UTIL_FEE);
        perp.touch();
    }

    function _positionHistory() internal view returns (bytes32) {
        return keccak256(
            abi.encode(
                perp.positions(posIds.maker1),
                perp.makerDetails(posIds.maker1),
                perp.positions(posIds.taker1),
                perp.takerDetails(posIds.taker1),
                perp.positions(posIds.taker2),
                perp.takerDetails(posIds.taker2)
            )
        );
    }

    function _pendingEconomics() internal view returns (bytes32) {
        uint256[3] memory ids = [posIds.maker1, posIds.taker1, posIds.taker2];
        bytes memory pending;
        for (uint256 i; i < ids.length; ++i) {
            if (ids[i] == 0) continue;
            PositionPreview memory p = perp.previewPosition(ids[i]);
            pending = abi.encode(
                pending, p.pendingLpFees, p.pendingFunding, p.pendingUtil, p.pendingReserveUtil, p.settledMargin
            );
        }
        return keccak256(pending);
    }
}

/// @dev Beacon recovery and EMA-window migration exercise their distinct accrual inputs here.
contract BeaconRecoveryAccrueTest is Base {
    // the initial and new beacon indices in whole dollars, as `IndexAndEmaFunding` and `MarkFunding` floor them
    uint256 internal constant INITIAL_INDEX_DOLLARS = INITIAL_INDEX / Q96;
    uint256 internal constant NEW_INDEX_DOLLARS = NEW_BEACON_INDEX / Q96;

    // Happy paths

    function test_setBeacon_RefreshesRatesWithNewBeaconIndexAndBoundaryEma() public {
        _installFunding(new IndexAndEmaFunding());

        IBeacon newBeacon = new FixedBeacon(NEW_BEACON_INDEX);
        vm.prank(address(governor));
        perp.setBeacon(newBeacon);

        Rates memory rates = perp.rates();
        assertEq(rates.fundingPerDay, _indexAndEmaRate(NEW_INDEX_DOLLARS, INITIAL_INDEX_DOLLARS));
        assertEq(rates.lastTouch, block.timestamp);
    }

    function test_setBeacon_ForwardsCurrentMarkToFundingModule() public {
        _installFunding(new MarkFunding());

        IBeacon newBeacon = new FixedBeacon(NEW_BEACON_INDEX);
        vm.prank(address(governor));
        perp.setBeacon(newBeacon);

        // The mark is anchored to the new $75 index; the AMM and index EMAs are still both $50, so the premium is
        // zero. MarkFunding floors that Q96 price to whole dollars so it fits in the int88 funding-rate return type.
        assertEq(perp.rates().fundingPerDay, int88(int256(NEW_INDEX_DOLLARS)));
    }

    function test_setBeacon_ConsecutiveEpochsAccrueOnceAndRecover() public {
        _installFunding(new IndexAndEmaFunding());
        _installToggleBeacon(INITIAL_INDEX); // epoch A remains readable at the first boundary
        int88 rateA = perp.rates().fundingPerDay;
        Cumulatives memory before = perp.cumulatives();
        uint256 elapsedA = EMA_WINDOW;
        skip(elapsedA);
        ToggleBeacon b = new ToggleBeacon(NEW_BEACON_INDEX);
        vm.prank(address(governor));
        perp.setBeacon(b);
        assertEq(perp.cumulatives().fundingX96, before.fundingX96 + _fundingAccrued(rateA, elapsedA));
        assertEq(perp.emas().index, INITIAL_INDEX, "readable A owns the elapsed observation");
        int88 rateB = _indexAndEmaRate(NEW_INDEX_DOLLARS, INITIAL_INDEX_DOLLARS);
        assertEq(perp.rates().fundingPerDay, rateB);
        assertNotEq(rateA, rateB, "epochs cache distinguishable funding rates");

        b.setFail(true);
        uint256 elapsedB = 2 * EMA_WINDOW;
        skip(elapsedB);
        uint256 indexC = INITIAL_INDEX * 9 / 10;
        IBeacon c = new FixedBeacon(indexC);
        vm.expectEmit(address(perp));
        emit IPerp.BeaconRecoveryUsed(address(b), address(c));
        vm.prank(address(governor));
        perp.setBeacon(c);
        assertEq(
            perp.cumulatives().fundingX96,
            before.fundingX96 + _fundingAccrued(rateA, elapsedA) + _fundingAccrued(rateB, elapsedB),
            "unequal epochs settle their own cached rates exactly once"
        );
        uint256 alpha = uint256(FixedPointMathLib.expWad(-int256(elapsedB * WAD / EMA_WINDOW)));
        uint256 expectedIndexEma = (INITIAL_INDEX * alpha + indexC * (WAD - alpha)) / WAD;
        assertEq(perp.emas().index, expectedIndexEma, "unreadable B falls back to incoming C");
        assertEq(perp.rates().fundingPerDay, _indexAndEmaRate(indexC / Q96, expectedIndexEma / Q96));
        assertEq(address(perp.modules().beacon), address(c));

        Cumulatives memory settled = perp.cumulatives();
        PricePair memory emas = perp.emas();
        Rates memory rates = perp.rates();
        vm.prank(address(governor));
        perp.setBeacon(c);
        assertEq(perp.cumulatives(), settled, "same timestamp cannot charge an old epoch again");
        assertEq(perp.emas(), emas);
        assertEq(perp.rates(), rates);
    }

    function test_setBeacon_ConsecutiveReadableEpochsSampleUpdatedOutgoingObservation() public {
        _installFunding(new IndexAndEmaFunding());
        {
            AccrualFees fees = new AccrualFees();
            fees.setRates(0.01e18, 0.02e18);
            vm.prank(address(governor));
            perp.setFeesModule(fees);
        }
        openMaker1();
        openTaker1();
        openTaker2();
        Rates memory a = perp.rates();
        Cumulatives memory before = perp.cumulatives();
        uint256 elapsedA = 2 hours;
        skip(elapsedA);
        FixedBeacon b = new FixedBeacon(NEW_BEACON_INDEX);
        vm.prank(address(governor));
        perp.setBeacon(b);
        Rates memory cachedB = perp.rates();
        PricePair memory emasB = perp.emas();
        uint256 observedB = INITIAL_INDEX * 6 / 5;
        b.setIndex(observedB);
        uint256 elapsedB = 4 hours;
        skip(elapsedB);
        PositionPreview[3] memory claims = _previews();
        assertGt(claims[0].pendingLpFees, 0, "readable A earned maker rewards");
        assertGt(claims[1].pendingUtil, 0);
        assertGt(claims[2].pendingUtil, claims[1].pendingUtil);
        assertNotEq(claims[1].pendingFunding, 0);
        assertNotEq(claims[2].pendingFunding, 0);
        bytes memory checkpoints = _positionCheckpoints();
        uint256 indexC = INITIAL_INDEX * 9 / 10;
        IBeacon c = new FixedBeacon(indexC);
        vm.prank(address(governor));
        perp.setBeacon(c);

        Cumulatives memory settledCumls = _assertEpochAccrual(before, a, cachedB, elapsedA, elapsedB);
        _assertBoundaryEmas(emasB, observedB, elapsedB, indexC);
        assertEq(_positionCheckpoints(), checkpoints, "handover cannot rebase earned position history");
        _assertEarnedClaims(claims);

        bytes memory settled = abi.encode(settledCumls, perp.rates(), perp.emas(), perp.capacity());
        vm.prank(address(governor));
        perp.setBeacon(c);
        assertEq(abi.encode(perp.cumulatives(), perp.rates(), perp.emas(), perp.capacity()), settled);
    }

    function test_setBeacon_UnreadableCurrent_SameBlockKeepsEmas() public {
        _installFunding(new IndexAndEmaFunding());

        ToggleBeacon oldBeacon = _installToggleBeacon(INITIAL_INDEX);
        oldBeacon.setFail(true);

        IBeacon newBeacon = new FixedBeacon(NEW_BEACON_INDEX);
        vm.prank(address(governor));
        perp.setBeacon(newBeacon);

        assertEq(perp.rates().fundingPerDay, _indexAndEmaRate(NEW_INDEX_DOLLARS, INITIAL_INDEX_DOLLARS));
        assertEq(perp.rates().lastTouch, block.timestamp);
    }

    function test_setBeacon_OutgoingBeaconUnreadable_AdvancesIndexEmaTowardIncoming() public {
        _installFunding(new IndexAndEmaFunding());

        ToggleBeacon oldBeacon = _installToggleBeacon(INITIAL_INDEX);
        oldBeacon.setFail(true);

        skip(EMA_WINDOW);

        IBeacon newBeacon = new FixedBeacon(NEW_BEACON_INDEX);
        vm.prank(address(governor));
        perp.setBeacon(newBeacon);

        // 50 + 25 * (1 - 1/e) ≈ 65.8 → 65 whole dollars
        assertEq(perp.rates().fundingPerDay, _indexAndEmaRate(NEW_INDEX_DOLLARS, 65));
    }

    function test_setBeacon_OutgoingBeaconReadable_IdleIntervalBlendsTowardOutgoing() public {
        _installFunding(new IndexAndEmaFunding());

        skip(EMA_WINDOW);

        IBeacon newBeacon = new FixedBeacon(NEW_BEACON_INDEX);
        vm.prank(address(governor));
        perp.setBeacon(newBeacon);

        assertEq(perp.rates().fundingPerDay, _indexAndEmaRate(NEW_INDEX_DOLLARS, INITIAL_INDEX_DOLLARS));
    }

    function test_setBeacon_OutgoingBeaconUnreadable_AdvancesAmmEmaFromPool() public {
        ToggleBeacon oldBeacon = _installToggleBeacon(INITIAL_INDEX);

        openMaker1();
        openTaker1();

        (,, uint256 ammPrice,) = perp.poolState();
        assertGt(ammPrice, INITIAL_INDEX);

        oldBeacon.setFail(true);
        skip(EMA_WINDOW);

        IBeacon newBeacon = new FixedBeacon(NEW_BEACON_INDEX);
        vm.prank(address(governor));
        perp.setBeacon(newBeacon);

        PricePair memory emas = perp.emas();
        assertGt(emas.ammPrice, INITIAL_INDEX, "emaAmm must blend toward live AMM");
        assertLt(emas.ammPrice, ammPrice);
        assertGt(emas.index, INITIAL_INDEX, "emaIndex must blend toward incoming");
        assertLt(emas.index, NEW_BEACON_INDEX);
    }

    function test_setEmaWindow_SettlesElapsedIntervalUnderOldWindow() public {
        _installFunding(new IndexAndEmaFunding());
        IBeacon newBeacon = new FixedBeacon(NEW_BEACON_INDEX);
        vm.prank(address(governor));
        perp.setBeacon(newBeacon);

        skip(EMA_WINDOW);
        vm.prank(users.perpOwner);
        perp.setEmaWindow(10 * EMA_WINDOW);

        // 50 + 25 * (1 - 1/e) ≈ 65.8 → 65 whole dollars under the old window
        assertEq(perp.rates().fundingPerDay, _indexAndEmaRate(NEW_INDEX_DOLLARS, 65));
        assertEq(perp.rates().lastTouch, block.timestamp);

        skip(EMA_WINDOW);
        perp.touch();
        assertEq(perp.rates().fundingPerDay, _indexAndEmaRate(NEW_INDEX_DOLLARS, 66));
    }

    // Helpers

    function _installFunding(IFunding newFunding) internal {
        vm.prank(address(governor));
        perp.setFundingModule(newFunding);
    }

    function _installToggleBeacon(uint256 index) internal returns (ToggleBeacon beacon) {
        beacon = new ToggleBeacon(index);
        vm.prank(address(governor));
        perp.setBeacon(beacon);
    }

    /// @dev Asserts that the beacon handover settled epoch A at its own rates and epoch B at the rates cached when B
    /// was installed, and returns the settled cumulatives.
    function _assertEpochAccrual(
        Cumulatives memory before,
        Rates memory a,
        Rates memory cachedB,
        uint256 elapsedA,
        uint256 elapsedB
    )
        internal
        view
        returns (Cumulatives memory settledCumls)
    {
        settledCumls = perp.cumulatives();
        assertEq(
            settledCumls.fundingX96,
            before.fundingX96 + _fundingAccrued(a.fundingPerDay, elapsedA)
                + _fundingAccrued(cachedB.fundingPerDay, elapsedB),
            "each readable epoch closes its own cached funding"
        );
        assertEq(
            settledCumls.longUtilPaymentsX96,
            before.longUtilPaymentsX96 + _utilAccrued(a, elapsedA, true) + _utilAccrued(cachedB, elapsedB, true)
        );
        assertEq(
            settledCumls.shortUtilPaymentsX96,
            before.shortUtilPaymentsX96 + _utilAccrued(a, elapsedA, false) + _utilAccrued(cachedB, elapsedB, false)
        );
    }

    /// @dev Asserts that B's observation `observedB` updated the EMAs over `elapsedB` and that the incoming beacon's
    /// `indexC` quotes against those boundary EMAs.
    function _assertBoundaryEmas(
        PricePair memory emasB,
        uint256 observedB,
        uint256 elapsedB,
        uint256 indexC
    )
        internal
        view
    {
        uint256 alpha = uint256(FixedPointMathLib.expWad(-int256(elapsedB * WAD / EMA_WINDOW)));
        uint256 indexEma = (INITIAL_INDEX * alpha + observedB * (WAD - alpha)) / WAD;
        assertEq(perp.emas().index, indexEma, "sample updated B, not its installation value or C");
        (,, uint256 amm,) = perp.poolState();
        uint256 ammEma = (emasB.ammPrice * alpha + amm * (WAD - alpha)) / WAD;
        assertEq(perp.emas().ammPrice, ammEma);
        uint256 premium = FixedPointMathLib.min(indexEma - ammEma, indexC * MAX_PREMIUM_RATIO / WAD);
        assertEq(perp.rates().lastMark, indexC - premium, "incoming C spot uses the outgoing boundary EMA");
        assertEq(perp.rates().fundingPerDay, _indexAndEmaRate(indexC / Q96, indexEma / Q96));
    }

    /// @dev Asserts that maker 1, taker 1 and taker 2 keep the pending economics of `claims`.
    function _assertEarnedClaims(PositionPreview[3] memory claims) internal view {
        PositionPreview[3] memory current = _previews();
        // Oracle rotation changes valuation; these comparisons preserve only the already-earned economics.
        assertEq(current[0].pendingLpFees, claims[0].pendingLpFees);
        assertEq(current[0].pendingFunding, claims[0].pendingFunding);
        for (uint256 i = 1; i < current.length; ++i) {
            assertEq(current[i].pendingFunding, claims[i].pendingFunding);
            assertEq(current[i].pendingUtil, claims[i].pendingUtil);
            assertEq(current[i].pendingReserveUtil, claims[i].pendingReserveUtil);
        }
    }

    /// @dev The stored checkpoints of maker 1, taker 1 and taker 2.
    function _positionCheckpoints() internal view returns (bytes memory) {
        return abi.encode(
            perp.positions(posIds.maker1),
            perp.makerDetails(posIds.maker1),
            perp.positions(posIds.taker1),
            perp.takerDetails(posIds.taker1),
            perp.positions(posIds.taker2),
            perp.takerDetails(posIds.taker2)
        );
    }

    /// @dev The previews of maker 1, taker 1 and taker 2.
    function _previews() internal view returns (PositionPreview[3] memory previews) {
        previews[0] = perp.previewPosition(posIds.maker1);
        previews[1] = perp.previewPosition(posIds.taker1);
        previews[2] = perp.previewPosition(posIds.taker2);
    }

    function _fundingAccrued(int88 rate, uint256 dt) internal pure returns (int256) {
        uint256 dtDays = dt * Q96 / ONE_DAY;
        return int256(rate) * int256(dtDays) / int256(WAD);
    }

    function _utilAccrued(Rates memory cached, uint256 dt, bool long) internal pure returns (uint256) {
        uint256 markedDays = (dt * Q96 / ONE_DAY) * cached.lastMark / Q96;
        return markedDays * (long ? cached.longUtilFeePerDay : cached.shortUtilFeePerDay) / WAD;
    }

    /// @dev The rate `IndexAndEmaFunding` reports for a spot index and an index EMA, both in whole dollars.
    function _indexAndEmaRate(uint256 indexDollars, uint256 emaIndexDollars) internal pure returns (int88) {
        return int88(int256(indexDollars * 1e12 + emaIndexDollars));
    }
}
