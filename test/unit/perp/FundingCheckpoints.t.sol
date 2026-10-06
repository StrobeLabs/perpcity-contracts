// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../UnitBase.sol";
import {Perp} from "src/Perp.sol";
import {Funding} from "src/modules/Funding.sol";
import {Pricing} from "src/modules/Pricing.sol";
import {PriceImpact} from "src/modules/PriceImpact.sol";
import {
    Cumulatives,
    Modules,
    OpenMakerParams,
    OpenTakerParams,
    PositionPreview,
    Rates
} from "src/libraries/Structs.sol";
import {Q96, USDC, WAD} from "src/libraries/Constants.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";
import {SafeTransferLib} from "@solady/src/utils/SafeTransferLib.sol";

/// @dev Funding must not depend on how an interval is split into touches, whether or not the rate meets its cap.
contract FundingCheckpointsTest is Base {
    using FixedPointMathLib for *;
    using SafeTransferLib for address;

    uint24 internal constant WINDOW = 1 hours;
    uint256 internal constant KEEPER_INTERVAL = 4 hours;
    uint256 internal constant ATTACKER_TOUCHES = 24;
    uint128 internal constant MAKER_MARGIN = 2_000e6;
    uint128 internal constant MAKER_LIQUIDITY = 20 * MAKER_1_LIQUIDITY;
    int256 internal constant LONG_SIZE = 5e6;
    uint256 internal constant MAX_PREMIUM_RATIO = 0.02e18;

    Funding internal funding;
    Perp internal market;
    uint256 internal takerId;
    uint256 internal makerId;

    struct Outcome {
        Rates rates;
        Cumulatives cumls;
        PositionPreview taker;
        PositionPreview maker;
    }

    function setUp() public override {
        super.setUp();

        // Deploy funding, pricing, and price-impact parameters.
        Modules memory m = modules;
        funding = new Funding(address(this), 0.05e18, 1e18);
        m.funding = funding;
        m.pricing = new Pricing(address(this), MAX_PREMIUM_RATIO);
        m.priceImpact = new PriceImpact(address(this), 0.02e18);
        market = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER,
                address(marketGovernor),
                m,
                WINDOW,
                LATENCY,
                bytes32("funding-checkpoints"),
                openWithdrawalConfig()
            )
        );

        OpenMakerParams memory makerParams = maker1Params;
        makerParams.margin = MAKER_MARGIN;
        makerParams.liquidity = MAKER_LIQUIDITY;
        deal(USDC, MAKER_1_OPENER, MAKER_MARGIN);
        vm.startPrank(MAKER_1_OPENER);
        USDC.safeApprove(address(market), type(uint256).max);
        makerId = market.openMaker(makerParams);
        vm.stopPrank();

        // A long lifts the AMM above the index, so the funding rate climbs while nobody trades.
        takerId = _openTaker(TAKER_1_OPENER, TAKER_1_HOLDER, 100e6, LONG_SIZE);
    }

    function test_fundingIndependentOfTouchCadence() public {
        Outcome memory keeper = _assertCadenceIndependent();
        assertGt(keeper.taker.pendingFunding, 0.1e6, "longs pay a material amount");
        assertLt(keeper.rates.fundingPerDay, _cap(), "rate stays below the cap");
    }

    /// @dev A 5% index gap lifts the spot spread above the cap, so the rate meets the cap inside the interval.
    function test_fundingIndependentOfTouchCadence_WhenRateMeetsCap() public {
        _gapIndex(-500);
        assertLt(market.rates().fundingPerDay, _cap(), "rate starts below the cap");

        Outcome memory keeper = _assertCadenceIndependent();
        assertGt(keeper.taker.pendingFunding, 0.1e6, "longs pay a material amount");
        assertEq(keeper.rates.fundingPerDay, _cap(), "rate ends at the cap");
    }

    /// @dev After a gap the EMA spread sits above the cap; the index then recovers, so the spread relaxes below the cap
    /// and the rate leaves it inside the interval.
    function test_fundingIndependentOfTouchCadence_WhenRateLeavesCap() public {
        _gapIndex(-600);
        skip(2 hours);
        market.touch();
        _gapIndex(-50);
        Rates memory recovered = market.rates();
        assertEq(recovered.fundingPerDay, _cap(), "rate starts at the cap");

        Outcome memory keeper = _assertCadenceIndependent();
        assertGt(keeper.taker.pendingFunding, 0.1e6, "longs pay a material amount");
        assertGt(keeper.rates.fundingPerDay, 0, "rate ends positive");
        assertLt(keeper.rates.fundingPerDay, _cap(), "rate ends below the cap");
    }

    /// @dev An 8% index rise drives the spread through zero to the lower cap: longs end up being paid.
    function test_fundingIndependentOfTouchCadence_WhenRateMeetsLowerCap() public {
        _gapIndex(800);

        Outcome memory keeper = _assertCadenceIndependent();
        assertLt(keeper.taker.pendingFunding, -0.1e6, "longs are paid a material amount");
        assertEq(keeper.rates.fundingPerDay, -_cap(), "rate ends at the lower cap");
    }

    /// @dev A legal high-price, long-window market still has more than $5/perp of funding left after 42 windows.
    function test_lateTouchPreservesFundingTail() public {
        updateBeacon(1e6 * Q96);
        Modules memory m = modules;
        m.funding = new Funding(address(this), 5e12, Q96);
        uint24 window = type(uint24).max;
        Perp highPriceMarket = Perp(
            PERP_FACTORY.createPerp(
                PERP_OWNER, address(marketGovernor), m, window, LATENCY, bytes32("tail"), openWithdrawalConfig()
            )
        );
        updateBeacon(100 * Q96);
        skip(window);
        highPriceMarket.touch();
        updateBeacon(1e6 * Q96);
        highPriceMarket.touch();
        int256 initial = highPriceMarket.cumulatives().fundingX96;
        uint256 before = vm.snapshotState();
        skip(80 * uint256(window));
        highPriceMarket.touch();
        int256 whole = highPriceMarket.cumulatives().fundingX96 - initial;

        vm.revertToState(before);
        skip(42 * uint256(window));
        highPriceMarket.touch();
        assertGt(highPriceMarket.rates().fundingPerDay, 0, "EMA tail must survive the checkpoint");
        int256 checkpoint = highPriceMarket.cumulatives().fundingX96;
        skip(38 * uint256(window));
        highPriceMarket.touch();
        assertGt(highPriceMarket.cumulatives().fundingX96 - checkpoint, int256(5 * Q96), "remaining funding");
        assertApproxEqAbs(highPriceMarket.cumulatives().fundingX96 - initial, whole, 1e16, "late-touch funding");
    }

    function test_fundingIndependentOfTouchCadence_NearLiquidation() public {
        _gapIndex(-3580);
        Outcome memory keeper = _assertCadenceIndependent();
        assertGt(keeper.taker.equity, 0, "position remains solvent");
        assertTrue(keeper.taker.liquidatable, "funding tips the position below maintenance");
    }

    /// forge-config: default.fuzz.runs = 64
    /// forge-config: ci.fuzz.runs = 512
    function testFuzz_fundingIndependentOfTouchSchedule(uint256[8] memory gaps, int256 indexGapBps) public {
        indexGapBps = _bound(indexGapBps, -2000, 2000);
        if (indexGapBps != 0) _gapIndex(indexGapBps);

        uint256 start = vm.snapshotState();

        skip(KEEPER_INTERVAL);
        market.touch();
        Outcome memory keeper = _outcome();

        vm.revertToState(start);
        uint256 remaining = KEEPER_INTERVAL;
        for (uint256 i; i < gaps.length; ++i) {
            uint256 gap = _bound(gaps[i], 0, remaining);
            remaining -= gap;
            skip(gap);
            market.touch();
        }
        skip(remaining);
        market.touch();

        _assertSameOutcome(_outcome(), keeper);
    }

    /// @dev Uncapped, unit multiplier, flat EMAs, premium p: size q owes q * p * (dt - W(1 - e^(-dt/W))) / 1 day.
    function test_fundingMatchesContinuousIntegral() public {
        (,, uint256 ammPrice,) = market.poolState();
        uint256 premium = ammPrice - INITIAL_INDEX;

        skip(KEEPER_INTERVAL);
        market.touch();

        uint256 decay = uint256(FixedPointMathLib.expWad(-int256(KEEPER_INTERVAL * WAD / WINDOW)));
        uint256 effectiveSeconds = KEEPER_INTERVAL * WAD - WINDOW * (WAD - decay);
        uint256 expected = uint256(LONG_SIZE).fullMulDiv(premium, Q96).fullMulDiv(effectiveSeconds, 1 days * WAD);
        // Settlement rounds against the payer.
        assertApproxEqAbs(uint256(market.previewPosition(takerId).pendingFunding), expected, 1);
    }

    /// @dev Accrual reads the module live, cap included: an unsandwiched change reprices the whole elapsed interval as
    /// if it had applied throughout, while the documented touch, set, touch batch confines it to the future.
    function test_fundingParameterChange_RepricesElapsedIntervalUnlessCheckpointed() public {
        _gapIndex(-500);
        uint256 start = vm.snapshotState();

        skip(KEEPER_INTERVAL);
        market.touch();
        int256 unchanged = market.previewPosition(takerId).pendingFunding;

        vm.revertToState(start);
        funding.setMaxFundingPerDayPercent(0.03e18);
        for (uint256 i; i < ATTACKER_TOUCHES; ++i) {
            skip(KEEPER_INTERVAL / ATTACKER_TOUCHES);
            market.touch();
        }
        int256 repriced = market.previewPosition(takerId).pendingFunding;
        assertLt(repriced, unchanged - 0.1e6, "a 3% cap binds sooner");

        vm.revertToState(start);
        skip(KEEPER_INTERVAL);
        funding.setMaxFundingPerDayPercent(0.03e18);
        market.touch();
        assertApproxEqAbs(
            market.previewPosition(takerId).pendingFunding, repriced, 2, "unsandwiched change reprices the interval"
        );

        vm.revertToState(start);
        skip(KEEPER_INTERVAL);
        market.touch();
        funding.setMaxFundingPerDayPercent(0.03e18);
        market.touch();
        assertEq(market.previewPosition(takerId).pendingFunding, unchanged, "checkpointed change leaves the interval");
    }

    /*//////////////////////////////////////////////////////////////////////////
                                      HELPERS
    //////////////////////////////////////////////////////////////////////////*/

    /// @dev Settles the next keeper interval once, then as ATTACKER_TOUCHES evenly spaced touches, and requires both
    /// schedules to agree. Returns the keeper outcome so callers can assert what the scenario exercised.
    function _assertCadenceIndependent() internal returns (Outcome memory keeper) {
        uint256 start = vm.snapshotState();

        skip(KEEPER_INTERVAL);
        market.touch();
        keeper = _outcome();

        vm.revertToState(start);
        for (uint256 i; i < ATTACKER_TOUCHES; ++i) {
            skip(KEEPER_INTERVAL / ATTACKER_TOUCHES);
            market.touch();
        }

        _assertSameOutcome(_outcome(), keeper);
    }

    function _assertSameOutcome(Outcome memory actual, Outcome memory expected) internal pure {
        // Q128 EMA checkpoints retain the same final rate and mark, up to numerical rounding.
        assertApproxEqAbs(actual.rates.fundingPerDay, expected.rates.fundingPerDay, 100, "rate");
        assertApproxEqRel(actual.rates.lastMark, expected.rates.lastMark, 1, "mark");
        // Funding settlement allows an atom per side.
        assertApproxEqAbs(actual.taker.pendingFunding, expected.taker.pendingFunding, 2, "taker funding");
        assertApproxEqAbs(actual.maker.pendingFunding, expected.maker.pendingFunding, 2, "maker funding");
        assertApproxEqRel(actual.cumls.fundingX96, expected.cumls.fundingX96, 1e6, "cumulative funding");
        assertEq(actual.taker.liquidatable, expected.taker.liquidatable, "liquidatable");
        assertEq(actual.taker.backstoppable, expected.taker.backstoppable, "backstoppable");
    }

    function _outcome() internal view returns (Outcome memory o) {
        o.rates = market.rates();
        o.cumls = market.cumulatives();
        o.taker = market.previewPosition(takerId);
        o.maker = market.previewPosition(makerId);
    }

    /// @dev Moves the index by `bps` and checkpoints the market, so the EMA path starts from the pre-gap EMAs.
    function _gapIndex(int256 bps) internal {
        updateBeacon(uint256(int256(INITIAL_INDEX) * (10_000 + bps) / 10_000));
        market.touch();
    }

    function _index() internal view returns (uint256 index) {
        (index,) = modules.beacon.index();
    }

    /// @dev The module's cap at the current index.
    function _cap() internal view returns (int88) {
        return int88(int256(_index().fullMulDiv(funding.maxFundingPerDayPercent(), Q96)));
    }

    function _openTaker(address opener, address holder, uint128 margin, int256 size) internal returns (uint256) {
        deal(USDC, opener, margin);
        vm.startPrank(opener);
        USDC.safeApprove(address(market), type(uint256).max);
        uint256 id = market.openTaker(
            OpenTakerParams({
                holder: holder,
                margin: margin,
                perpDelta: size,
                amt1Limit: size > 0 ? type(uint256).max : 0,
                maxTotalFee: type(uint256).max,
                deadline: uint64(block.timestamp)
            })
        );
        vm.stopPrank();
        return id;
    }
}
