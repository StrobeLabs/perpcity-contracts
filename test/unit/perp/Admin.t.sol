// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerp} from "src/interfaces/IPerp.sol";
import {Base} from "../../UnitBase.sol";
import {Perp} from "src/Perp.sol";
import {Pricing} from "src/modules/Pricing.sol";
import {ConfigurableBeacon, FixedBeacon, RevertingBeacon, ToggleBeacon} from "../../mocks/Beacon.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";
import "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import "src/libraries/Structs.sol";
import {Vm} from "forge-std/Vm.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";

contract FixedFunding is IFunding {
    int88 public immutable fundingRate;

    constructor(int88 _fundingRate) {
        fundingRate = _fundingRate;
    }

    function funding(PricePair memory, PricePair memory, uint256) external view returns (int88) {
        return fundingRate;
    }

    function averageFunding(PricePair memory, PricePair memory, uint256, uint256) external view returns (int88) {
        return fundingRate;
    }
}

contract IndexAndEmaFunding is IFunding {
    using SafeCastLib for *;

    function funding(PricePair memory spots, PricePair memory emas, uint256) external pure returns (int88) {
        uint256 encoded = uint256(spots.index) / Q96 * 1e12 + uint256(emas.index) / Q96;
        return encoded.toInt256().toInt88();
    }

    function averageFunding(PricePair memory spots, PricePair memory emas, uint256, uint256)
        external
        view
        returns (int88)
    {
        return this.funding(spots, emas, 0);
    }
}

contract MarkFunding is IFunding {
    using SafeCastLib for *;

    function funding(PricePair memory, PricePair memory, uint256 markPrice) external pure returns (int88) {
        return (markPrice / Q96).toInt256().toInt88();
    }

    function averageFunding(PricePair memory, PricePair memory, uint256, uint256) external pure returns (int88) {
        return 0;
    }
}

contract FixedFees is IFees {
    uint64 public immutable longFee;
    uint64 public immutable shortFee;

    constructor(uint64 _longFee, uint64 _shortFee) {
        longFee = _longFee;
        shortFee = _shortFee;
    }

    function fees(uint128, PricePair memory, PricePair memory) external pure returns (uint24, uint24, uint24) {
        return (0, 0, 0);
    }

    function utilFees(uint256, uint256) external view returns (uint64, uint64) {
        return (longFee, shortFee);
    }

    function liqFee() external pure returns (uint24) {
        return 0;
    }

    function maxSwapFee() external pure returns (uint256) {
        return 0;
    }
}

contract MutableFunding is IFunding {
    int88 public rate;

    function setRate(int88 rate_) external {
        rate = rate_;
    }

    function funding(PricePair memory, PricePair memory, uint256) external view returns (int88) {
        return rate;
    }

    function averageFunding(PricePair memory, PricePair memory, uint256, uint256) external view returns (int88) {
        return rate;
    }
}

contract AdminTest is Base {
    using SafeTransferLib for address;

    Perp public perp;

    function setUp() public override {
        super.setUp();
        perp = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), modules, EMA_WINDOW, LATENCY, PERP_SALT, openWithdrawalConfig()
            )
        );
    }

    function test_syncProtocolFee_RefreshesNonzeroRate() public {
        uint256 newProtocolFee = MAX_PROTOCOL_FEE;
        vm.prank(CORE_OWNER);
        PROTOCOL_FEE_MANAGER.setProtocolFee(newProtocolFee);

        vm.expectEmit(address(perp));
        emit IPerp.ProtocolFeeSynced(newProtocolFee);
        perp.syncProtocolFee();
        assertEq(perp.protocolFee(), newProtocolFee, "cached protocol fee");
    }

    function test_setBeacon() public {
        IBeacon newBeacon = new FixedBeacon(60 * Q96);
        vm.prank(address(marketGovernor));
        perp.setBeacon(newBeacon);
        IBeacon beacon = perp.modules().beacon;
        assertEq(address(beacon), address(newBeacon));
    }

    function test_setBeacon_RefreshesRatesWithNewBeaconIndexAndBoundaryEma() public {
        IFunding funding = new IndexAndEmaFunding();
        vm.startPrank(address(marketGovernor));
        perp.setFundingModule(funding);

        IBeacon newBeacon = new FixedBeacon(75 * Q96);
        perp.setBeacon(newBeacon);
        vm.stopPrank();

        Rates memory rates = perp.rates();
        assertEq(rates.fundingPerDay, int88(75 * 1e12 + 50));
        assertEq(rates.lastTouch, block.timestamp);
    }

    function test_setBeacon_ForwardsCurrentMarkToFundingModule() public {
        IFunding funding = new MarkFunding();
        vm.startPrank(address(marketGovernor));
        perp.setFundingModule(funding);

        IBeacon newBeacon = new FixedBeacon(75 * Q96);
        perp.setBeacon(newBeacon);
        vm.stopPrank();

        // The mark is anchored to the new $75 index; the AMM and index EMAs are still both $50, so the premium is
        // zero. MarkFunding floors that Q96 price to whole dollars so it fits in the int88 funding-rate return type.
        assertEq(perp.rates().fundingPerDay, int88(75));
    }

    /// @dev Characterizes the intended beacon-migration semantics: the index EMA deliberately
    /// carries the old beacon's history at the switch and converges to the new beacon's index
    /// over EMA_WINDOW, so EMA-derived pricing/funding transition smoothly rather than jumping.
    /// The IndexAndEmaFunding module encodes (spot index, index EMA) in whole dollars as
    /// spot * 1e12 + ema, so the stored funding rate exposes the EMA trajectory.
    function test_setBeacon_IndexEmaConvergesToNewBeaconOverWindow() public {
        IFunding funding = new IndexAndEmaFunding();
        vm.startPrank(address(marketGovernor));
        perp.setFundingModule(funding);

        IBeacon newBeacon = new FixedBeacon(75 * Q96);
        perp.setBeacon(newBeacon);
        vm.stopPrank();

        // at the switch: new spot, EMA still entirely old-beacon history
        assertEq(perp.rates().fundingPerDay, int88(75 * 1e12 + 50));

        // one EMA window later the gap has closed by 1 - 1/e: 50 + 25 * 0.632... = 65.8
        skip(EMA_WINDOW);
        perp.touch();
        assertEq(perp.rates().fundingPerDay, int88(75 * 1e12 + 65));

        // many windows later the EMA has fully converged to the new beacon's index
        skip(100 * uint256(EMA_WINDOW));
        perp.touch();
        assertEq(perp.rates().fundingPerDay, int88(75 * 1e12 + 75));
    }

    function test_setPricingModule() public {
        IPricing newPricing = new Pricing(CORE_OWNER, 0.1e18);
        vm.prank(address(marketGovernor));
        perp.setPricingModule(newPricing);
        IPricing pricing = perp.modules().pricing;
        assertEq(address(pricing), address(newPricing));
    }

    function test_setFundingModule() public {
        int88 newFundingRate = 0.02e18;
        IFunding newFunding = new FixedFunding(newFundingRate);
        vm.prank(address(marketGovernor));
        perp.setFundingModule(newFunding);
        IFunding funding = perp.modules().funding;
        Rates memory rates = perp.rates();
        assertEq(address(funding), address(newFunding));
        assertEq(rates.fundingPerDay, newFundingRate);
        assertEq(rates.lastTouch, block.timestamp);
    }

    function test_setFeesModule() public {
        uint64 newLongFee = 0.03e18;
        uint64 newShortFee = 0.04e18;
        IFees newFees = new FixedFees(newLongFee, newShortFee);
        vm.prank(address(marketGovernor));
        perp.setFeesModule(newFees);
        IFees fees = perp.modules().fees;
        Rates memory rates = perp.rates();
        assertEq(address(fees), address(newFees));
        assertEq(rates.longUtilFeePerDay, newLongFee);
        assertEq(rates.shortUtilFeePerDay, newShortFee);
        assertEq(rates.lastTouch, block.timestamp);
    }

    function test_setMarginRatiosModule() public {
        IMarginRatios newMarginRatios = IMarginRatios(makeAddr("newMarginRatios"));
        vm.prank(address(marketGovernor));
        perp.setMarginRatiosModule(newMarginRatios);
        IMarginRatios marginRatios = perp.modules().marginRatios;
        assertEq(address(marginRatios), address(newMarginRatios));
    }

    function test_setPriceImpactModule() public {
        IPriceImpact newPriceImpact = IPriceImpact(makeAddr("newPriceImpact"));
        vm.mockCall(
            address(newPriceImpact),
            abi.encodeWithSelector(IPriceImpact.sqrtPriceBounds.selector),
            abi.encode(MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96)
        );
        vm.prank(address(marketGovernor));
        perp.setPriceImpactModule(newPriceImpact);
        IPriceImpact priceImpact = perp.modules().priceImpact;
        assertEq(address(priceImpact), address(newPriceImpact));
    }

    function test_abdicate() public {
        bytes4 selector = perp.setBeacon.selector;
        vm.prank(address(marketGovernor));
        perp.abdicate(selector);
        assertEq(perp.abdicated(selector), true);
    }

    function test_setBeacon_Reverts_NotGovernor() public {
        IBeacon newBeacon = IBeacon(makeAddr("newBeacon"));
        vm.expectRevert(Errors.NotGovernor.selector);
        perp.setBeacon(newBeacon);

        vm.prank(PERP_OWNER); // the market owner is not the governor
        vm.expectRevert(Errors.NotGovernor.selector);
        perp.setBeacon(newBeacon);
    }

    /// @dev Abdication is permanent and survives the governor itself: no schedule, no delay, no override.
    function test_setBeacon_Reverts_Abdicated() public {
        IBeacon newBeacon = IBeacon(makeAddr("newBeacon"));
        vm.startPrank(address(marketGovernor));
        perp.abdicate(perp.setBeacon.selector);
        vm.expectRevert(Errors.Abdicated.selector);
        perp.setBeacon(newBeacon);
        vm.stopPrank();
    }

    /// @dev Abdication covers every governor selector, including rotation, handoff, and abdicate itself.
    function test_abdicate_CoversGovernanceSelectors() public {
        vm.startPrank(address(marketGovernor));
        perp.abdicate(perp.setGovernor.selector);
        vm.expectRevert(Errors.Abdicated.selector);
        perp.setGovernor(makeAddr("NEW_GOVERNOR"));

        perp.abdicate(perp.setWithdrawalController.selector);
        vm.expectRevert(Errors.Abdicated.selector);
        perp.setWithdrawalController(address(1));

        perp.abdicate(perp.setTvlCap.selector);
        vm.expectRevert(Errors.Abdicated.selector);
        perp.setTvlCap(1e6);

        perp.abdicate(perp.abdicate.selector);
        vm.expectRevert(Errors.Abdicated.selector);
        perp.abdicate(perp.setBeacon.selector);
        vm.stopPrank();
    }

    /// @dev The real governance path: schedule through the OpenZeppelin timelock, wait, execute.
    function test_setBeacon_ThroughRealTimelock() public {
        IBeacon newBeacon = new FixedBeacon(60 * Q96);
        executeViaGovernor(address(perp), abi.encodeCall(Perp.setBeacon, newBeacon));
        IBeacon beacon = perp.modules().beacon;
        assertEq(address(beacon), address(newBeacon));
    }

    function test_touch_setRate_touch_SettlesElapsedAtOldRate() public {
        int88 oldRate = 0.01e18;
        int88 newRate = 0.03e18;
        MutableFunding funding = _installMutableFunding(oldRate);

        skip(1 days);
        int256 fundingBefore = perp.cumulatives().fundingX96;

        perp.touch();
        funding.setRate(newRate);
        perp.touch();

        assertEq(perp.cumulatives().fundingX96, fundingBefore + _fundingAccrued(oldRate, 1 days));
        assertEq(perp.rates().fundingPerDay, newRate);
        assertEq(perp.rates().lastTouch, block.timestamp);
    }

    function test_secondSameBlockTouch_CachesNewRateWithZeroElapsedAccrual() public {
        int88 oldRate = 0.01e18;
        int88 newRate = 0.03e18;
        MutableFunding funding = _installMutableFunding(oldRate);

        skip(1 days);
        perp.touch();
        funding.setRate(newRate);
        perp.touch();

        int256 fundingAfterBatch = perp.cumulatives().fundingX96;
        assertEq(perp.rates().fundingPerDay, newRate);

        skip(1 days);
        perp.touch();
        assertEq(perp.cumulatives().fundingX96, fundingAfterBatch + _fundingAccrued(newRate, 1 days));
        assertEq(perp.rates().fundingPerDay, newRate);
    }

    function test_setBeacon_Reverts_ZeroAddress() public {
        vm.prank(address(marketGovernor));
        vm.expectRevert(Errors.ZeroAddress.selector);
        perp.setBeacon(IBeacon(address(0)));
    }

    function test_setBeacon_Reverts_NewBeaconReverting() public {
        IBeacon before = perp.modules().beacon;
        IBeacon newBeacon = new RevertingBeacon();
        vm.prank(address(marketGovernor));
        vm.expectRevert(Errors.BeaconIndexUnreadable.selector);
        perp.setBeacon(newBeacon);
        IBeacon afterBeacon = perp.modules().beacon;
        assertEq(address(afterBeacon), address(before));
    }

    function test_setBeacon_Reverts_NewIndexOutOfRange() public {
        IBeacon before = perp.modules().beacon;
        IBeacon newBeacon = new FixedBeacon(type(uint256).max);
        vm.prank(address(marketGovernor));
        vm.expectRevert(Errors.PriceOutsideRange.selector);
        perp.setBeacon(newBeacon);
        IBeacon afterBeacon = perp.modules().beacon;
        assertEq(address(afterBeacon), address(before));
    }

    function test_setBeacon_Reverts_NewInvalidWhenCurrentUnreadable() public {
        ToggleBeacon oldBeacon = _installToggleBeacon(INITIAL_INDEX);
        oldBeacon.setFail(true);

        IBeacon before = perp.modules().beacon;
        IBeacon newBeacon = new RevertingBeacon();
        vm.prank(address(marketGovernor));
        vm.expectRevert(Errors.BeaconIndexUnreadable.selector);
        perp.setBeacon(newBeacon);
        IBeacon afterBeacon = perp.modules().beacon;
        assertEq(address(afterBeacon), address(before));
    }

    function test_setBeacon_WhenCurrentReverts() public {
        ToggleBeacon oldBeacon = _installToggleBeacon(INITIAL_INDEX);
        oldBeacon.setFail(true);

        IBeacon newBeacon = new FixedBeacon(75 * Q96);
        vm.prank(address(marketGovernor));
        perp.setBeacon(newBeacon);

        IBeacon beacon = perp.modules().beacon;
        assertEq(address(beacon), address(newBeacon));
    }

    function test_setBeacon_EmitsBeaconRecoveryUsed() public {
        ToggleBeacon oldBeacon = _installToggleBeacon(INITIAL_INDEX);
        oldBeacon.setFail(true);
        IBeacon newBeacon = new FixedBeacon(75 * Q96);

        vm.recordLogs();
        vm.prank(address(marketGovernor));
        perp.setBeacon(newBeacon);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertTrue(_hasTopic(logs, IPerp.BeaconRecoveryUsed.selector));
        assertTrue(_hasTopic(logs, IPerp.SetBeacon.selector));
        IBeacon beacon = perp.modules().beacon;
        assertEq(address(beacon), address(newBeacon));
    }

    function test_touch_Reverts_WhenCurrentBeaconUnreadable() public {
        ToggleBeacon oldBeacon = _installToggleBeacon(INITIAL_INDEX);
        oldBeacon.setFail(true);

        vm.expectRevert(Errors.BeaconIndexUnreadable.selector);
        perp.touch();

        IBeacon newBeacon = new FixedBeacon(75 * Q96);
        vm.prank(address(marketGovernor));
        perp.setBeacon(newBeacon);
        perp.touch();
    }

    function test_setBeacon_DoesNotEmitBeaconRecoveryUsed() public {
        IBeacon newBeacon = new FixedBeacon(60 * Q96);

        vm.recordLogs();
        vm.prank(address(marketGovernor));
        perp.setBeacon(newBeacon);

        assertFalse(_hasTopic(vm.getRecordedLogs(), IPerp.BeaconRecoveryUsed.selector));
        IBeacon beacon = perp.modules().beacon;
        assertEq(address(beacon), address(newBeacon));
    }

    function test_setBeacon_WhenCurrentIndexOutOfRange() public {
        ToggleBeacon oldBeacon = _installToggleBeacon(INITIAL_INDEX);
        oldBeacon.setRaw(type(uint256).max);

        IBeacon newBeacon = new FixedBeacon(75 * Q96);
        vm.recordLogs();
        vm.prank(address(marketGovernor));
        perp.setBeacon(newBeacon);

        assertTrue(_hasTopic(vm.getRecordedLogs(), IPerp.BeaconRecoveryUsed.selector));
        IBeacon beacon = perp.modules().beacon;
        assertEq(address(beacon), address(newBeacon));
    }

    function test_setBeacon_UnreadableCurrent_AccruesStoredRatesOnce() public {
        int88 oldRate = 0.01e18;
        _installMutableFunding(oldRate);
        ToggleBeacon oldBeacon = _installToggleBeacon(INITIAL_INDEX);
        oldBeacon.setFail(true);

        skip(1 days);
        int256 fundingBefore = perp.cumulatives().fundingX96;

        IBeacon newBeacon = new FixedBeacon(75 * Q96);
        vm.prank(address(marketGovernor));
        perp.setBeacon(newBeacon);

        assertEq(perp.cumulatives().fundingX96, fundingBefore + _fundingAccrued(oldRate, 1 days));
        int256 fundingAfter = perp.cumulatives().fundingX96;
        perp.touch();
        assertEq(perp.cumulatives().fundingX96, fundingAfter);
    }

    function test_setBeacon_UnreadableCurrent_SameBlockKeepsEmas() public {
        IFunding funding = new IndexAndEmaFunding();
        vm.prank(address(marketGovernor));
        perp.setFundingModule(funding);

        ToggleBeacon oldBeacon = _installToggleBeacon(INITIAL_INDEX);
        oldBeacon.setFail(true);

        IBeacon newBeacon = new FixedBeacon(75 * Q96);
        vm.prank(address(marketGovernor));
        perp.setBeacon(newBeacon);

        assertEq(perp.rates().fundingPerDay, int88(75 * 1e12 + 50));
        assertEq(perp.rates().lastTouch, block.timestamp);
    }

    function test_setBeacon_OutgoingBeaconUnreadable_AdvancesIndexEmaTowardIncoming() public {
        IFunding funding = new IndexAndEmaFunding();
        vm.prank(address(marketGovernor));
        perp.setFundingModule(funding);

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
        IFunding funding = new IndexAndEmaFunding();
        vm.prank(address(marketGovernor));
        perp.setFundingModule(funding);

        skip(EMA_WINDOW);

        IBeacon newBeacon = new FixedBeacon(75 * Q96);
        vm.prank(address(marketGovernor));
        perp.setBeacon(newBeacon);

        assertEq(perp.rates().fundingPerDay, int88(75 * 1e12 + 50));
    }

    function test_setBeacon_OutgoingBeaconReadable_DoesNotRereadOutgoingBeacon() public {
        ToggleBeacon oldBeacon = _installToggleBeacon(INITIAL_INDEX);
        IBeacon newBeacon = new FixedBeacon(75 * Q96);

        vm.expectCall(address(oldBeacon), abi.encodeCall(IBeacon.index, ()), 1);
        vm.prank(address(marketGovernor));
        perp.setBeacon(newBeacon);
    }

    function test_setBeacon_OutgoingBeaconUnreadable_DoesNotRereadOutgoingBeacon() public {
        ToggleBeacon oldBeacon = _installToggleBeacon(INITIAL_INDEX);
        oldBeacon.setFail(true);
        IBeacon newBeacon = new FixedBeacon(75 * Q96);

        vm.expectCall(address(oldBeacon), abi.encodeCall(IBeacon.index, ()), 1);
        vm.prank(address(marketGovernor));
        perp.setBeacon(newBeacon);
    }

    function test_setBeacon_OutgoingBeaconUnreadable_AdvancesAmmEmaFromPool() public {
        ToggleBeacon oldBeacon = _installToggleBeacon(INITIAL_INDEX);

        deal(USDC, MAKER_1_OPENER, MAKER_1_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(perp), MAKER_1_MARGIN);
        perp.openMaker(maker1Params);
        vm.stopPrank();

        deal(USDC, TAKER_1_OPENER, TAKER_1_MARGIN);
        vm.startPrank(TAKER_1_OPENER);
        USDC.safeApprove(address(perp), TAKER_1_MARGIN);
        perp.openTaker(taker1Params);
        vm.stopPrank();

        (,, uint256 ammPrice,) = perp.poolState();
        assertGt(ammPrice, INITIAL_INDEX);

        oldBeacon.setFail(true);
        skip(EMA_WINDOW);

        vm.recordLogs();
        IBeacon newBeacon = new FixedBeacon(75 * Q96);
        vm.prank(address(marketGovernor));
        perp.setBeacon(newBeacon);

        PricePair memory emas = _lastEmas(vm.getRecordedLogs());
        assertGt(emas.ammPrice, INITIAL_INDEX, "emaAmm must blend toward live AMM");
        assertLt(emas.ammPrice, ammPrice);
        assertGt(emas.index, INITIAL_INDEX, "emaIndex must blend toward incoming");
        assertLt(emas.index, 75 * Q96);
    }

    function test_setEmaWindow() public {
        vm.expectEmit(address(perp));
        emit IPerp.SetEmaWindow(20 minutes);
        vm.prank(PERP_OWNER);
        perp.setEmaWindow(20 minutes);
        assertEq(perp.emaWindow(), 20 minutes);
    }

    function test_setEmaWindow_Reverts_NotOwner() public {
        vm.expectRevert(Ownable.Unauthorized.selector);
        perp.setEmaWindow(20 minutes);

        vm.prank(address(marketGovernor)); // the governor is not the market owner
        vm.expectRevert(Ownable.Unauthorized.selector);
        perp.setEmaWindow(20 minutes);
    }

    function test_setEmaWindow_Reverts_EmaWindowTooLow() public {
        vm.prank(PERP_OWNER);
        vm.expectRevert(Errors.EmaWindowTooLow.selector);
        perp.setEmaWindow(0);
    }

    /// @dev The elapsed interval settles under the outgoing window; the new window only shapes decay from the
    /// change onward. With the beacon at $75 and the index EMA at $50, one old window elapses (decay 1 - 1/e
    /// -> $65.8) before the switch to a 10x window; the next old-window-sized interval then decays by only
    /// 1 - e^(-0.1) -> $66.7, where the old window would have produced $71.6.
    function test_setEmaWindow_SettlesElapsedIntervalUnderOldWindow() public {
        IFunding funding = new IndexAndEmaFunding();
        vm.startPrank(address(marketGovernor));
        perp.setFundingModule(funding);
        perp.setBeacon(new FixedBeacon(75 * Q96));
        vm.stopPrank();

        skip(EMA_WINDOW);
        vm.prank(PERP_OWNER);
        perp.setEmaWindow(10 * EMA_WINDOW);

        assertEq(perp.rates().fundingPerDay, int88(75 * 1e12 + 65));
        assertEq(perp.rates().lastTouch, block.timestamp);

        skip(EMA_WINDOW);
        perp.touch();
        assertEq(perp.rates().fundingPerDay, int88(75 * 1e12 + 66));
    }

    function test_setEmaWindow_Reverts_WhenBeaconUnreadable() public {
        ToggleBeacon beacon = _installToggleBeacon(INITIAL_INDEX);
        beacon.setFail(true);

        vm.prank(PERP_OWNER);
        vm.expectRevert(Errors.BeaconIndexUnreadable.selector);
        perp.setEmaWindow(20 minutes);
    }

    function test_setLatency() public {
        vm.expectEmit(address(perp));
        emit IPerp.SetLatency(48 hours);
        vm.prank(PERP_OWNER);
        perp.setLatency(48 hours);
        assertEq(perp.latency(), 48 hours);
    }

    function test_setLatency_Reverts_NotOwner() public {
        vm.expectRevert(Ownable.Unauthorized.selector);
        perp.setLatency(48 hours);

        vm.prank(address(marketGovernor)); // the governor is not the market owner
        vm.expectRevert(Ownable.Unauthorized.selector);
        perp.setLatency(48 hours);
    }

    /// @dev Raising latency is the recovery path for a market whose beacon updates slower than the configured
    /// latency, so the setter must not accrue: accrual reads the beacon, which reverts while stale.
    function test_setLatency_RecoversStaleMarket() public {
        ConfigurableBeacon beacon = new ConfigurableBeacon(INITIAL_INDEX, block.timestamp);
        vm.prank(address(marketGovernor));
        perp.setBeacon(beacon);

        skip(uint256(LATENCY) + 1);
        vm.expectRevert(Errors.StaleBeaconIndex.selector);
        perp.touch();

        vm.prank(PERP_OWNER);
        perp.setLatency(LATENCY + 24 hours);
        perp.touch();
    }

    function test_setLatency_LoweredLatencyMakesObservationStale() public {
        ConfigurableBeacon beacon = new ConfigurableBeacon(INITIAL_INDEX, block.timestamp);
        vm.prank(address(marketGovernor));
        perp.setBeacon(beacon);

        skip(1 hours);
        perp.touch(); // a one-hour-old observation is fresh under the 24-hour fixture latency

        vm.prank(PERP_OWNER);
        perp.setLatency(30 minutes);
        vm.expectRevert(Errors.StaleBeaconIndex.selector);
        perp.touch();
    }

    function _installMutableFunding(int88 rate) internal returns (MutableFunding funding) {
        funding = new MutableFunding();
        funding.setRate(rate);
        vm.prank(address(marketGovernor));
        perp.setFundingModule(funding);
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

    function _hasTopic(Vm.Log[] memory logs, bytes32 topic) internal pure returns (bool) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == topic) return true;
        }
        return false;
    }

    function _lastEmas(Vm.Log[] memory logs) internal pure returns (PricePair memory emas) {
        for (uint256 i = logs.length; i > 0; --i) {
            if (logs[i - 1].topics[0] == IPerp.RatesAndEmasRefreshed.selector) {
                (, emas) = abi.decode(logs[i - 1].data, (Rates, PricePair));
                return emas;
            }
        }
        revert("RatesAndEmasRefreshed not found");
    }
}
