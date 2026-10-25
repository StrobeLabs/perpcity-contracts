// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {IPerp} from "src/interfaces/IPerp.sol";
import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import {MAX_PROTOCOL_FEE, MAX_SQRT_PRICE_X96, MIN_SQRT_PRICE_X96, USDC} from "src/libraries/Constants.sol";
import {Errors} from "src/libraries/Errors.sol";
import {
    IBeacon,
    IFees,
    IFunding,
    IMarginRatios,
    IPriceImpact,
    IPricing,
    OpenTakerParams,
    SwapResult
} from "src/libraries/Structs.sol";
import {Pricing} from "src/modules/Pricing.sol";
import {Perp} from "src/Perp.sol";

import {Base} from "../../Base.sol";
import {ConfigurableBeacon, FixedBeacon, RevertingBeacon, ToggleBeacon} from "../../mocks/Beacon.sol";
import {FlatFees} from "../../mocks/Fees.sol";
import {SettableFunding} from "../../mocks/Funding.sol";
import {PerpMock} from "../../mocks/PerpMock.sol";
import {TakerActionExpected} from "../../utils/TakerActionExpected.sol";

contract AdminTest is Base {
    using SafeTransferLib for address;
    uint24 internal constant NEW_EMA_WINDOW = 20 minutes;
    uint32 internal constant NEW_LATENCY = 48 hours;

    address internal newGovernor;

    function setUp() public override {
        super.setUp();
        newGovernor = makeAddr("newGovernor");
    }

    // Reverts

    function test_setBeacon_Reverts_NotGovernor() public {
        expectRevert_NotGovernor(abi.encodeCall(Perp.setBeacon, (IBeacon(makeAddr("newBeacon")))));
    }

    /// @dev Abdication is permanent and survives the governor itself: no schedule, no delay, no override.
    function test_setBeacon_Reverts_Abdicated() public {
        IBeacon newBeacon = IBeacon(makeAddr("newBeacon"));
        vm.startPrank(address(governor));
        perp.abdicate(perp.setBeacon.selector);
        vm.expectRevert(Errors.Abdicated.selector);
        perp.setBeacon(newBeacon);
        vm.stopPrank();
    }

    function test_setBeacon_Reverts_ZeroAddress() public {
        vm.prank(address(governor));
        vm.expectRevert(Errors.ZeroAddress.selector);
        perp.setBeacon(IBeacon(address(0)));
    }

    function test_setBeacon_Reverts_NewBeaconReverting() public {
        IBeacon newBeacon = new RevertingBeacon();
        vm.prank(address(governor));
        vm.expectRevert(Errors.BeaconIndexUnreadable.selector);
        perp.setBeacon(newBeacon);
    }

    function test_setBeacon_Reverts_NewIndexOutOfRange() public {
        IBeacon newBeacon = new FixedBeacon(type(uint256).max);
        vm.prank(address(governor));
        vm.expectRevert(Errors.PriceOutsideRange.selector);
        perp.setBeacon(newBeacon);
    }

    function test_setEmaWindow_Reverts_NotOwner() public {
        expectRevert_NotOwner(abi.encodeCall(Perp.setEmaWindow, (NEW_EMA_WINDOW)));
    }

    function test_setEmaWindow_Reverts_EmaWindowTooLow() public {
        vm.prank(users.perpOwner);
        vm.expectRevert(Errors.EmaWindowTooLow.selector);
        perp.setEmaWindow(0);
    }

    function test_setLatency_Reverts_NotOwner() public {
        expectRevert_NotOwner(abi.encodeCall(Perp.setLatency, (NEW_LATENCY)));
    }

    function test_setGovernor_Reverts_ZeroAddress() public {
        vm.expectRevert(Errors.ZeroAddress.selector);
        vm.prank(address(governor));
        perp.setGovernor(address(0));
    }

    function test_setBeacon_Reverts_IncomingStale() public {
        ConfigurableBeacon incoming = new ConfigurableBeacon(INITIAL_INDEX, block.timestamp);

        skip(LATENCY + 1);
        vm.prank(address(governor));
        vm.expectRevert(Errors.StaleBeaconIndex.selector);
        perp.setBeacon(incoming);
    }

    // Happy paths

    /// @dev Abdication covers every governor selector, including rotation, handoff, and abdicate itself.
    function test_abdicate_CoversGovernanceSelectors() public {
        vm.startPrank(address(governor));
        perp.abdicate(perp.setGovernor.selector);
        vm.expectRevert(Errors.Abdicated.selector);
        perp.setGovernor(newGovernor);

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

    /// @dev Raising latency is the recovery path for a market whose beacon updates slower than the configured
    /// latency, so the setter must not accrue: accrual reads the beacon, which reverts while stale.
    function test_setLatency_RecoversStalePerp() public {
        ConfigurableBeacon beacon = new ConfigurableBeacon(INITIAL_INDEX, block.timestamp);
        vm.prank(address(governor));
        perp.setBeacon(beacon);

        skip(uint256(LATENCY) + 1);
        vm.expectRevert(Errors.StaleBeaconIndex.selector);
        perp.touch();

        vm.prank(users.perpOwner);
        perp.setLatency(LATENCY + 24 hours);
        perp.touch();
    }

    function test_setLatency_LoweredLatencyMakesObservationStale() public {
        ConfigurableBeacon beacon = new ConfigurableBeacon(INITIAL_INDEX, block.timestamp);
        vm.prank(address(governor));
        perp.setBeacon(beacon);

        skip(1 hours);
        perp.touch(); // a one-hour-old observation is fresh under the 24-hour fixture latency

        vm.prank(users.perpOwner);
        perp.setLatency(30 minutes);
        vm.expectRevert(Errors.StaleBeaconIndex.selector);
        perp.touch();
    }

    function test_syncProtocolFee_RefreshesNonzeroRate() public {
        uint256 newProtocolFee = MAX_PROTOCOL_FEE;
        vm.prank(users.owner);
        protocolFeeManager.setProtocolFee(newProtocolFee);

        vm.expectEmit(address(perp));
        emit IPerp.ProtocolFeeSynced(newProtocolFee);
        perp.syncProtocolFee();
        assertEq(perp.protocolFee(), newProtocolFee, "cached protocol fee");
    }

    function test_syncProtocolFee_ProspectiveCacheIsMarketLocalAndPreservesAccrual() public {
        upgradeToPerpMock(perp);
        openMaker1();
        openTaker1();
        assertGt(perp.feeFund().protocolFees, 0, "historical protocol claim exists");
        vm.prank(users.owner);
        protocolFeeManager.setProtocolFee(MAX_PROTOCOL_FEE);
        assertEq(perp.protocolFee(), PROTOCOL_FEE, "manager update cannot reprice an existing cache");
        _assertCachedProtocolFeeExecution(perp, PROTOCOL_FEE);

        Perp fresh = createPerp(modules);
        openMaker(fresh, maker1Params());
        assertEq(
            address(fresh.protocolFeeManager()), address(protocolFeeManager), "factory supplies canonical provenance"
        );
        assertEq(fresh.protocolFee(), MAX_PROTOCOL_FEE, "new market snapshots the current canonical rate");
        _assertCachedProtocolFeeExecution(fresh, uint24(MAX_PROTOCOL_FEE));

        skip(1 hours);
        assertGt(perp.previewPosition(posIds.taker1).pendingUtil, 0, "sync occurs with unclosed economics");
        bytes32 before = _protocolSyncState();
        vm.expectEmit(address(perp));
        emit IPerp.ProtocolFeeSynced(MAX_PROTOCOL_FEE);
        vm.prank(users.taker2);
        perp.syncProtocolFee();
        assertEq(perp.protocolFee(), MAX_PROTOCOL_FEE);
        assertEq(_protocolSyncState(), before, "sync only changes the prospective fee cache");
        perp.syncProtocolFee();
        assertEq(_protocolSyncState(), before, "repeated sync cannot settle or rewrite history");
        _assertCachedProtocolFeeExecution(perp, uint24(MAX_PROTOCOL_FEE));
    }

    function test_setPricingModule() public {
        IPricing newPricing = new Pricing(users.owner, MAX_PREMIUM_RATIO);
        vm.expectEmit(address(perp));
        emit IPerp.SetPricingModule(address(newPricing));
        vm.prank(address(governor));
        perp.setPricingModule(newPricing);
        IPricing pricingModule = perp.modules().pricing;
        assertEq(address(pricingModule), address(newPricing));
    }

    function test_setFundingModule() public {
        int88 newFundingRate = 0.02e18;
        SettableFunding newFunding = new SettableFunding();
        newFunding.setRate(newFundingRate);
        vm.expectEmit(address(perp));
        emit IPerp.SetFundingModule(address(newFunding));
        vm.prank(address(governor));
        perp.setFundingModule(newFunding);
        IFunding fundingModule = perp.modules().funding;
        assertEq(address(fundingModule), address(newFunding));
    }

    function test_setFeesModule() public {
        uint64 newLongFee = 0.03e18;
        uint64 newShortFee = 0.04e18;
        IFees newFees = new FlatFees(0, 0, 0, newLongFee, newShortFee, 0);
        vm.expectEmit(address(perp));
        emit IPerp.SetFeesModule(address(newFees));
        vm.prank(address(governor));
        perp.setFeesModule(newFees);
        IFees feesModule = perp.modules().fees;
        assertEq(address(feesModule), address(newFees));
    }

    function test_setMarginRatiosModule() public {
        IMarginRatios newMarginRatios = IMarginRatios(makeAddr("newMarginRatios"));
        vm.expectEmit(address(perp));
        emit IPerp.SetMarginRatiosModule(address(newMarginRatios));
        vm.prank(address(governor));
        perp.setMarginRatiosModule(newMarginRatios);
        IMarginRatios marginRatiosModule = perp.modules().marginRatios;
        assertEq(address(marginRatiosModule), address(newMarginRatios));
    }

    function test_setPriceImpactModule() public {
        IPriceImpact newPriceImpact = IPriceImpact(makeAddr("newPriceImpact"));
        vm.mockCall(
            address(newPriceImpact),
            abi.encodeWithSelector(IPriceImpact.sqrtPriceBounds.selector),
            abi.encode(MIN_SQRT_PRICE_X96, MAX_SQRT_PRICE_X96)
        );
        vm.expectEmit(address(perp));
        emit IPerp.SetPriceImpactModule(address(newPriceImpact));
        vm.prank(address(governor));
        perp.setPriceImpactModule(newPriceImpact);
        IPriceImpact priceImpactModule = perp.modules().priceImpact;
        assertEq(address(priceImpactModule), address(newPriceImpact));
    }

    function test_abdicate() public {
        bytes4 selector = perp.setBeacon.selector;
        vm.expectEmit(address(perp));
        emit IPerp.Abdicate(selector);
        vm.prank(address(governor));
        perp.abdicate(selector);
        assertEq(perp.abdicated(selector), true);
    }

    function test_setBeacon_EmitsBeaconRecoveryUsed() public {
        ToggleBeacon oldBeacon = _installToggleBeacon(INITIAL_INDEX);
        oldBeacon.setFail(true);
        IBeacon newBeacon = new FixedBeacon(NEW_BEACON_INDEX);

        vm.expectEmit(address(perp));
        emit IPerp.BeaconRecoveryUsed(address(oldBeacon), address(newBeacon));
        vm.expectEmit(address(perp));
        emit IPerp.SetBeacon(address(newBeacon));
        vm.prank(address(governor));
        perp.setBeacon(newBeacon);

        IBeacon beacon = perp.modules().beacon;
        assertEq(address(beacon), address(newBeacon));
    }

    function test_setBeacon_DoesNotEmitBeaconRecoveryUsed() public {
        IBeacon newBeacon = new FixedBeacon(NEW_BEACON_INDEX);

        vm.expectEmit(address(perp));
        emit IPerp.SetBeacon(address(newBeacon));
        vm.expectEmit(false, false, false, false, address(perp), 0);
        emit IPerp.BeaconRecoveryUsed(address(0), address(0));
        vm.prank(address(governor));
        perp.setBeacon(newBeacon);

        IBeacon beacon = perp.modules().beacon;
        assertEq(address(beacon), address(newBeacon));
    }

    function test_setBeacon_OutgoingBeaconReadable_DoesNotRereadOutgoingBeacon() public {
        ToggleBeacon oldBeacon = _installToggleBeacon(INITIAL_INDEX);
        IBeacon newBeacon = new FixedBeacon(NEW_BEACON_INDEX);

        vm.expectCall(address(oldBeacon), abi.encodeCall(IBeacon.index, ()), 1);
        vm.prank(address(governor));
        perp.setBeacon(newBeacon);
    }

    function test_setBeacon_OutgoingBeaconUnreadable_DoesNotRereadOutgoingBeacon() public {
        ToggleBeacon oldBeacon = _installToggleBeacon(INITIAL_INDEX);
        oldBeacon.setFail(true);
        IBeacon newBeacon = new FixedBeacon(NEW_BEACON_INDEX);

        vm.expectCall(address(oldBeacon), abi.encodeCall(IBeacon.index, ()), 1);
        vm.prank(address(governor));
        perp.setBeacon(newBeacon);
    }

    function test_setEmaWindow() public {
        vm.expectEmit(address(perp));
        emit IPerp.SetEmaWindow(NEW_EMA_WINDOW);
        vm.prank(users.perpOwner);
        perp.setEmaWindow(NEW_EMA_WINDOW);
        assertEq(perp.emaWindow(), NEW_EMA_WINDOW);
    }

    function test_setLatency() public {
        vm.expectEmit(address(perp));
        emit IPerp.SetLatency(NEW_LATENCY);
        vm.prank(users.perpOwner);
        perp.setLatency(NEW_LATENCY);
        assertEq(perp.latency(), NEW_LATENCY);
    }

    function test_setGovernor() public {
        vm.expectEmit(address(perp));
        emit IPerp.SetGovernor(newGovernor);
        vm.prank(address(governor));
        perp.setGovernor(newGovernor);
        assertEq(perp.governor(), newGovernor);
    }

    // Helpers

    function _assertCachedProtocolFeeExecution(Perp market, uint24 rate) internal {
        int256 amount = TAKER_1_PERP_DELTA / 4;
        SwapResult memory expected =
            TakerActionExpected.swap(market, amount, MAKER_1_TICK_LOWER, MAKER_1_TICK_UPPER, rate);
        uint256 previousClaim = market.feeFund().protocolFees;
        OpenTakerParams memory params = taker1Params();
        params.perpDelta = amount;
        vm.expectEmit(address(market));
        emit IPerp.TakerOpened(market.nextPosId(), users.taker1, params.margin, expected, 0);
        uint256 id = openTaker(market, params);
        assertEq(market.feeFund().protocolFees, previousClaim + expected.protocolFeeAmt);
        assertEq(market.positions(id).margin, params.margin - uint256(expected.totalFeeAmt));
    }

    function _protocolSyncState() internal view returns (bytes32) {
        bytes memory positions;
        for (uint256 id = 1; id < perp.nextPosId(); ++id) {
            positions = abi.encode(
                positions, perp.positionOwner(id), perp.positions(id), perp.makerDetails(id), perp.takerDetails(id)
            );
        }
        return keccak256(
            abi.encode(
                perp.cumulatives(),
                perp.rates(),
                PerpMock(address(perp)).emas(),
                perp.utilizationBand(),
                perp.capacity(),
                perp.openInterest(),
                perp.fundingState(),
                perp.solvencyState(),
                perp.feeFund(),
                USDC.balanceOf(address(perp)),
                positions
            )
        );
    }

    function _installToggleBeacon(uint256 index) internal returns (ToggleBeacon beacon) {
        beacon = new ToggleBeacon(index);
        vm.prank(address(governor));
        perp.setBeacon(beacon);
    }
}
