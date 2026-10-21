// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {FixedPointMathLib} from "solady/src/utils/FixedPointMathLib.sol";
import {IFees} from "src/interfaces/modules/IFees.sol";
import {IPerp} from "src/interfaces/IPerp.sol";
import "src/libraries/Constants.sol";
import "src/libraries/Structs.sol";
import {SignedFixedPointMathLib} from "src/libraries/SignedFixedPointMathLib.sol";
import {Base} from "../../Base.sol";
import {PerpMock} from "../../mocks/PerpMock.sol";
import {SafeCastLib} from "solady/src/utils/SafeCastLib.sol";
import {FixedBeacon, ToggleBeacon} from "../../mocks/Beacon.sol";
import {Pricing} from "src/modules/Pricing.sol";
import {PriceImpact} from "src/modules/PriceImpact.sol";
import {SettableMarginRatios} from "../../utils/PerpTestModules.sol";
import {SettableFunding} from "../../utils/PerpTestModules.sol";
import {TakerActionExpected} from "../../utils/TakerActionExpected.sol";
import {UtilizationReference} from "../../utils/UtilizationReference.sol";

contract AccrualFees is IFees {
    uint64 public longRate;
    uint64 public shortRate;

    /// @dev Sets the next utilization rates without replacing the module.
    function setRates(uint64 long_, uint64 short_) external {
        longRate = long_;
        shortRate = short_;
    }

    /// @dev No swap fees in the accrual fixture.
    function fees(uint128, PricePair memory, PricePair memory) external pure returns (uint24, uint24, uint24) {
        return (0, 0, 0);
    }

    /// @dev No keeper reward in the accrual fixture.
    function liqFee() external pure returns (uint24) {
        return 0;
    }

    /// @dev No swap fee budget.
    function maxSwapFee() external pure returns (uint256) {
        return 0;
    }

    /// @dev Returns the configured rates independently of utilization.
    function utilFees(uint256, uint256) external view returns (uint64, uint64) {
        return (longRate, shortRate);
    }
}

/// @dev Accrue runs in openMaker, adjustMaker, moveMaker, liquidateMaker, backstopMaker, openTaker,
/// adjustTaker, liquidateTaker, backstopTaker, touch, setBeacon, setEmaWindow and the five module setters.
/// Funding, cumulatives, rates and EMA refresh effects are tested here; utilization allocation lives in Utilization.
/// Entry-point tests assert settlement and their own writes without repeating these effects.
contract AccrueTest is Base {
    using FixedPointMathLib for uint256;
    using SignedFixedPointMathLib for int256;

    bytes internal setterCall;
    SettableFunding internal fixedFunding;
    AccrualFees internal fixedFees;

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

    function setUp() public override {
        super.setUp();
        fixedFunding = new SettableFunding();
        fixedFees = new AccrualFees();
        Modules memory m = modules;
        m.funding = fixedFunding;
        m.fees = fixedFees;
        perp = createPerp(m);
        upgradeToPerpMock(perp);
        perp.touch();
    }

    // Happy paths

    function test_accrue_SameTimestampPreservesCumulativesAndEmas() public {
        Cumulatives memory before = perp.cumulatives();
        PricePair memory emas = PerpMock(address(perp)).emas();
        updateBeacon(INITIAL_INDEX * 2);
        vm.expectEmit(false, false, false, false, address(perp), 0);
        emit IPerp.CumulativesAccrued(before);
        _assertTouch(0, 0);
        assertEq(abi.encode(perp.cumulatives()), abi.encode(before));
        assertEq(abi.encode(PerpMock(address(perp)).emas()), abi.encode(emas));
    }

    function test_accrue_ElapsedWithZeroRatesEmitsUnchangedCumulatives() public {
        _assertTouch(1 days, 0);
    }

    function test_accrue_CachesFundingProspectivelyForBothSigns() public {
        _positions();
        fixedFees.setRates(0.01e18, 0.02e18);
        fixedFunding.setRate(1e18);
        perp.touch();
        fixedFunding.setRate(-1e18);
        _assertTouch(1 days, -1e18);
        assertNotEq(perp.cumulatives().fundingCorrectionX128, 0);
        fixedFunding.setRate(1e18);
        _assertTouch(1 days, 1e18);
    }

    function test_accrue_LongUtilizationOnly() public {
        _positions();
        fixedFees.setRates(1e18, 0);
        perp.touch();
        _assertTouch(1 days, 0);
    }

    function test_accrue_ShortUtilizationOnly() public {
        _positions();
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
        _positions();
        fixedFees.setRates(0.01e18, 0.02e18);
        updateBeacon(INITIAL_INDEX * 2);
        perp.touch();
        assertEq(abi.encode(perp.capacity()), abi.encode(Capacity(0, 0)));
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
        assertEq(abi.encode(perp.capacity()), abi.encode(cap));
        assertEq(abi.encode(perp.utilizationBand()), abi.encode(band));
    }

    function test_refresh_MarginOnlyReusesUnchangedBand() public {
        openMaker1();
        Capacity memory cap = perp.capacity();
        vm.expectEmit(address(perp));
        emit IPerp.CapacityUpdated(cap);
        vm.prank(users.maker1);
        perp.adjustMaker(makerMarginParams(posIds.maker1, 0));
        assertEq(abi.encode(perp.capacity()), abi.encode(cap));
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
        assertEq(abi.encode(PerpMock(address(perp)).emas()), abi.encode(emas));
    }

    function test_setFundingModule_AccruesOutgoingCachedRates() public {
        _prepareSetterAccrual();
        SettableFunding next = new SettableFunding();
        next.setRate(-1e18);
        setterCall = abi.encodeCall(perp.setFundingModule, (next));
        _assertTouch(1 hours, -1e18);
        assertEq(address(perp.modules().funding), address(next));
    }

    function test_setFeesModule_AccruesOutgoingCachedRates() public {
        _prepareSetterAccrual();
        AccrualFees next = new AccrualFees();
        next.setRates(0.03e18, 0.04e18);
        fixedFees = next;
        setterCall = abi.encodeCall(perp.setFeesModule, (next));
        _assertTouch(1 hours, 1e18);
        assertEq(address(perp.modules().fees), address(next));
    }

    function test_setPricingModule_AccruesOutgoingCachedRates() public {
        _prepareSetterAccrual();
        Pricing next = new Pricing(users.owner, MAX_PREMIUM_RATIO);
        setterCall = abi.encodeCall(perp.setPricingModule, (next));
        _assertTouch(1 hours, 1e18);
        assertEq(address(perp.modules().pricing), address(next));
    }

    function test_setPriceImpactModule_AccruesOutgoingCachedRates() public {
        _prepareSetterAccrual();
        PriceImpact next = new PriceImpact(users.owner, PRICE_IMPACT_BOUND);
        setterCall = abi.encodeCall(perp.setPriceImpactModule, (next));
        _assertTouch(1 hours, 1e18);
        assertEq(address(perp.modules().priceImpact), address(next));
    }

    function test_setMarginRatiosModule_AccruesOutgoingCachedRates() public {
        _prepareSetterAccrual();
        SettableMarginRatios next = new SettableMarginRatios();
        setterCall = abi.encodeCall(perp.setMarginRatiosModule, (next));
        _assertTouch(1 hours, 1e18);
        assertEq(address(perp.modules().marginRatios), address(next));
    }

    // Helpers

    function _positions() internal {
        openMaker1();
        openTaker1();
        openTaker2();
    }

    function _assertTouch(uint256 elapsed, int88 nextFunding) internal {
        uint256 end = vm.getBlockTimestamp() + elapsed;
        TouchExpected memory e;
        e.cumls = perp.cumulatives();
        Rates memory cached = perp.rates();
        e.emas = PerpMock(address(perp)).emas();
        e.oi = perp.openInterest();
        Capacity memory cap = perp.capacity();
        FundingState memory fs = perp.fundingState();
        (, uint160 sqrtPrice, uint256 amm,) = perp.poolState();
        (e.index,) = perp.modules().beacon.index();
        uint256 dtDays = elapsed.fullMulDiv(Q96, ONE_DAY);
        int256 funding = int256(cached.fundingPerDay).sFullMulDiv(int256(dtDays), WAD, false);
        e.cumls.fundingX96 += funding;
        e.cumls.fundingDivSqrtPX192 += funding * int256(Q192 / sqrtPrice);
        if (fs.makerLiquidity != 0) {
            e.cumls
            .fundingCorrectionX128 += (-(fs.baseX96 + fs.inventoryX96)).sFullMulDiv(funding, 1 << 64, true)
                .sFullMulDiv(1, fs.makerLiquidity, true);
        }
        uint256 markedDays = dtDays.fullMulDiv(cached.lastMark, Q96);
        uint256 longFee = markedDays.mulWad(cached.longUtilFeePerDay);
        uint256 shortFee = markedDays.mulWad(cached.shortUtilFeePerDay);
        e.cumls.longUtilPaymentsX96 += longFee;
        e.cumls.shortUtilPaymentsX96 += shortFee;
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
            uint256 alpha = uint256(FixedPointMathLib.expWad(-int256(elapsed.divWad(EMA_WINDOW))));
            e.emas.ammPrice = uint128((e.emas.ammPrice * alpha + amm * (WAD - alpha)) / WAD);
            e.emas.index = uint128((e.emas.index * alpha + e.index * (WAD - alpha)) / WAD);
        }
        uint256 mark = perp.modules().pricing.fairPrice(amm, e.index, e.emas.ammPrice, e.emas.index);
        e.rates = Rates(nextFunding, fixedFees.longRate(), fixedFees.shortRate(), uint40(end), mark);
        (uint256 lower, uint256 upper) =
            perp.modules().priceImpact.sqrtPriceBounds(amm, e.index, e.emas.ammPrice, e.emas.index, mark);
        e.band = UtilizationBand(
            uint128(lower.max(MIN_SQRT_PRICE_X96).min(MAX_SQRT_PRICE_X96)),
            uint128(upper.max(MIN_SQRT_PRICE_X96).min(MAX_SQRT_PRICE_X96))
        );
        if (posIds.maker1 != 0) {
            (uint256 longX64, uint256 shortX64) =
                UtilizationReference.capacityX64(perp.makerDetails(posIds.maker1), sqrtPrice, e.band);
            e.capacity = Capacity(uint128(longX64 >> 64), uint128(shortX64 >> 64));
        }
        vm.warp(end);
        if (elapsed != 0) {
            if (longFee != 0 || shortFee != 0) {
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
            vm.expectEmit(address(perp));
            emit IPerp.CumulativesAccrued(e.cumls);
        }
        vm.expectEmit(address(perp));
        emit IPerp.CapacityUpdated(e.capacity);
        vm.expectEmit(address(perp));
        emit IPerp.RatesAndEmasRefreshed(e.rates, uint128(e.index), e.emas);
        if (setterCall.length == 0) {
            perp.touch();
        } else {
            vm.prank(address(marketGovernor));
            (bool ok, bytes memory error) = address(perp).call(setterCall);
            if (!ok) assembly ("memory-safe") { revert(add(error, 32), mload(error)) }
        }
        assertEq(abi.encode(perp.cumulatives()), abi.encode(e.cumls));
        assertEq(abi.encode(perp.rates()), abi.encode(e.rates));
        assertEq(abi.encode(PerpMock(address(perp)).emas()), abi.encode(e.emas));
        assertEq(abi.encode(perp.utilizationBand()), abi.encode(e.band));
        assertEq(abi.encode(perp.capacity()), abi.encode(e.capacity));
    }

    function _prepareSetterAccrual() internal {
        _positions();
        fixedFunding.setRate(1e18);
        fixedFees.setRates(0.01e18, 0.02e18);
        perp.touch();
    }
}

contract IndexAndEmaFunding is IFunding {
    using SafeCastLib for *;

    function funding(PricePair memory spots, PricePair memory emas, uint256) external pure returns (int88) {
        uint256 encoded = uint256(spots.index) / Q96 * 1e12 + uint256(emas.index) / Q96;
        return encoded.toInt256().toInt88();
    }
}

contract MarkFunding is IFunding {
    using SafeCastLib for *;

    function funding(PricePair memory, PricePair memory, uint256 markPrice) external pure returns (int88) {
        return (markPrice / Q96).toInt256().toInt88();
    }
}

/// @dev Beacon recovery and EMA-window migration exercise their distinct accrual inputs here.
contract BeaconRecoveryAccrueTest is Base {
    function setUp() public override {
        super.setUp();
        upgradeToPerpMock(perp);
    }

    // Happy paths

    function test_setBeacon_RefreshesRatesWithNewBeaconIndexAndBoundaryEma() public {
        IFunding newFunding = new IndexAndEmaFunding();
        vm.startPrank(address(marketGovernor));
        perp.setFundingModule(newFunding);

        IBeacon newBeacon = new FixedBeacon(75 * Q96);
        perp.setBeacon(newBeacon);
        vm.stopPrank();

        Rates memory rates = perp.rates();
        assertEq(rates.fundingPerDay, int88(75 * 1e12 + 50));
        assertEq(rates.lastTouch, block.timestamp);
    }

    function test_setBeacon_ForwardsCurrentMarkToFundingModule() public {
        IFunding newFunding = new MarkFunding();
        vm.startPrank(address(marketGovernor));
        perp.setFundingModule(newFunding);

        IBeacon newBeacon = new FixedBeacon(75 * Q96);
        perp.setBeacon(newBeacon);
        vm.stopPrank();

        // The mark is anchored to the new $75 index; the AMM and index EMAs are still both $50, so the premium is
        // zero. MarkFunding floors that Q96 price to whole dollars so it fits in the int88 funding-rate return type.
        assertEq(perp.rates().fundingPerDay, int88(75));
    }

    function test_setBeacon_UnreadableCurrent_AccruesStoredRatesOnce() public {
        int88 oldRate = 0.01e18;
        _installSettableFunding(oldRate);
        ToggleBeacon oldBeacon = _installToggleBeacon(INITIAL_INDEX);
        oldBeacon.setFail(true);

        skip(1 days);
        int256 fundingBefore = perp.cumulatives().fundingX96;

        IBeacon newBeacon = new FixedBeacon(75 * Q96);
        vm.prank(address(marketGovernor));
        perp.setBeacon(newBeacon);

        assertEq(perp.cumulatives().fundingX96, fundingBefore + _fundingAccrued(oldRate, 1 days));
    }

    function test_setBeacon_UnreadableCurrent_SameBlockKeepsEmas() public {
        IFunding newFunding = new IndexAndEmaFunding();
        vm.prank(address(marketGovernor));
        perp.setFundingModule(newFunding);

        ToggleBeacon oldBeacon = _installToggleBeacon(INITIAL_INDEX);
        oldBeacon.setFail(true);

        IBeacon newBeacon = new FixedBeacon(75 * Q96);
        vm.prank(address(marketGovernor));
        perp.setBeacon(newBeacon);

        assertEq(perp.rates().fundingPerDay, int88(75 * 1e12 + 50));
        assertEq(perp.rates().lastTouch, block.timestamp);
    }

    function test_setBeacon_OutgoingBeaconUnreadable_AdvancesIndexEmaTowardIncoming() public {
        IFunding newFunding = new IndexAndEmaFunding();
        vm.prank(address(marketGovernor));
        perp.setFundingModule(newFunding);

        ToggleBeacon oldBeacon = _installToggleBeacon(INITIAL_INDEX);
        oldBeacon.setFail(true);

        skip(EMA_WINDOW);

        IBeacon newBeacon = new FixedBeacon(75 * Q96);
        vm.prank(address(marketGovernor));
        perp.setBeacon(newBeacon);

        // 50 + 25 * (1 - 1/e) ≈ 65.8 → 65 whole dollars
        assertEq(perp.rates().fundingPerDay, int88(75 * 1e12 + 65));
    }

    function test_setBeacon_OutgoingBeaconReadable_IdleIntervalBlendsTowardOutgoing() public {
        IFunding newFunding = new IndexAndEmaFunding();
        vm.prank(address(marketGovernor));
        perp.setFundingModule(newFunding);

        skip(EMA_WINDOW);

        IBeacon newBeacon = new FixedBeacon(75 * Q96);
        vm.prank(address(marketGovernor));
        perp.setBeacon(newBeacon);

        assertEq(perp.rates().fundingPerDay, int88(75 * 1e12 + 50));
    }

    function test_setBeacon_OutgoingBeaconUnreadable_AdvancesAmmEmaFromPool() public {
        ToggleBeacon oldBeacon = _installToggleBeacon(INITIAL_INDEX);

        openMaker1();
        openTaker1();

        (,, uint256 ammPrice,) = perp.poolState();
        assertGt(ammPrice, INITIAL_INDEX);

        oldBeacon.setFail(true);
        skip(EMA_WINDOW);

        IBeacon newBeacon = new FixedBeacon(75 * Q96);
        vm.prank(address(marketGovernor));
        perp.setBeacon(newBeacon);

        PricePair memory emas = PerpMock(address(perp)).emas();
        assertGt(emas.ammPrice, INITIAL_INDEX, "emaAmm must blend toward live AMM");
        assertLt(emas.ammPrice, ammPrice);
        assertGt(emas.index, INITIAL_INDEX, "emaIndex must blend toward incoming");
        assertLt(emas.index, 75 * Q96);
    }

    function test_setEmaWindow_SettlesElapsedIntervalUnderOldWindow() public {
        IFunding newFunding = new IndexAndEmaFunding();
        vm.startPrank(address(marketGovernor));
        perp.setFundingModule(newFunding);
        perp.setBeacon(new FixedBeacon(75 * Q96));
        vm.stopPrank();

        skip(EMA_WINDOW);
        vm.prank(users.perpOwner);
        perp.setEmaWindow(10 * EMA_WINDOW);

        assertEq(perp.rates().fundingPerDay, int88(75 * 1e12 + 65));
        assertEq(perp.rates().lastTouch, block.timestamp);

        skip(EMA_WINDOW);
        perp.touch();
        assertEq(perp.rates().fundingPerDay, int88(75 * 1e12 + 66));
    }

    // Helpers

    function _installSettableFunding(int88 rate) internal returns (SettableFunding newFunding) {
        newFunding = new SettableFunding();
        newFunding.setRate(rate);
        vm.prank(address(marketGovernor));
        perp.setFundingModule(newFunding);
    }

    function _installToggleBeacon(uint256 index) internal returns (ToggleBeacon beacon) {
        beacon = new ToggleBeacon(index);
        vm.prank(address(marketGovernor));
        perp.setBeacon(beacon);
    }

    function _fundingAccrued(int88 rate, uint256 dt) internal pure returns (int256) {
        uint256 dtDays = dt * Q96 / ONE_DAY;
        return int256(rate) * int256(dtDays) / int256(WAD);
    }
}
