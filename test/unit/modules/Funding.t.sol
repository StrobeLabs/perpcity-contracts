// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {Funding} from "src/modules/Funding.sol";
import {PricePair} from "src/libraries/Structs.sol";
import {Q96, WAD} from "src/libraries/Constants.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {FundingReference} from "../../utils/FundingReference.sol";

contract FundingTest is Test {
    using SafeCastLib for uint256;

    address internal constant OWNER = address(0xA11CE);
    uint256 internal constant MAX_FUNDING_PER_DAY_PERCENT = 0.05e18;
    uint256 internal constant FUNDING_RATE_MULTIPLIER = 1e18;
    uint256 internal constant MAX_FUNDING = uint256(uint88(type(int88).max));

    Funding internal fundingModule;

    function setUp() public {
        fundingModule = new Funding(OWNER, MAX_FUNDING_PER_DAY_PERCENT, FUNDING_RATE_MULTIPLIER);
    }

    function test_constructor_setsOwnerAndFundingParameters() public view {
        assertEq(fundingModule.owner(), OWNER);
        assertEq(fundingModule.maxFundingPerDayPercent(), MAX_FUNDING_PER_DAY_PERCENT);
        assertEq(fundingModule.fundingRateMultiplier(), FUNDING_RATE_MULTIPLIER);
    }

    function test_constructor_revertsWhenMaxFundingPerDayPercentTooHigh() public {
        vm.expectRevert(Funding.MaxFundingPerDayPercentTooHigh.selector);
        new Funding(OWNER, WAD + 1, FUNDING_RATE_MULTIPLIER);
    }

    function test_constructor_revertsWhenFundingRateMultiplierTooHigh() public {
        vm.expectRevert(Funding.FundingRateMultiplierTooHigh.selector);
        new Funding(OWNER, MAX_FUNDING_PER_DAY_PERCENT, Q96 + 1);
    }

    function test_setMaxFundingPerDayPercent_updatesValue() public {
        vm.expectEmit(address(fundingModule));
        emit Funding.MaxFundingPerDayPercentSet(0.1e18);

        vm.prank(OWNER);
        fundingModule.setMaxFundingPerDayPercent(0.1e18);

        assertEq(fundingModule.maxFundingPerDayPercent(), 0.1e18);
    }

    function test_setMaxFundingPerDayPercent_revertsWhenUnauthorized() public {
        vm.expectRevert(Ownable.Unauthorized.selector);
        fundingModule.setMaxFundingPerDayPercent(0.1e18);
    }

    function test_setMaxFundingPerDayPercent_revertsWhenTooHigh() public {
        vm.prank(OWNER);
        vm.expectRevert(Funding.MaxFundingPerDayPercentTooHigh.selector);
        fundingModule.setMaxFundingPerDayPercent(WAD + 1);
    }

    function test_setFundingRateMultiplier_updatesValue() public {
        vm.expectEmit(address(fundingModule));
        emit Funding.FundingRateMultiplierSet(2e18);

        vm.prank(OWNER);
        fundingModule.setFundingRateMultiplier(2e18);

        assertEq(fundingModule.fundingRateMultiplier(), 2e18);
    }

    function test_setFundingRateMultiplier_revertsWhenUnauthorized() public {
        vm.expectRevert(Ownable.Unauthorized.selector);
        fundingModule.setFundingRateMultiplier(2e18);
    }

    function test_setFundingRateMultiplier_revertsWhenTooHigh() public {
        vm.prank(OWNER);
        vm.expectRevert(Funding.FundingRateMultiplierTooHigh.selector);
        fundingModule.setFundingRateMultiplier(Q96 + 1);
    }

    function test_funding_returnsEmaSpreadWhenBelowCap() public view {
        int88 result = fundingModule.funding(
            _spots(100e18), PricePair({ammPrice: _q96Price(101e18), index: _q96Price(100e18)}), _q96Price(100e18)
        );

        assertEq(result, int88(1e18));
    }

    function test_funding_appliesFundingRateMultiplier() public {
        vm.prank(OWNER);
        fundingModule.setFundingRateMultiplier(2e18);

        int88 result = fundingModule.funding(
            _spots(100e18), PricePair({ammPrice: _q96Price(101e18), index: _q96Price(100e18)}), _q96Price(100e18)
        );

        assertEq(result, int88(2e18));
    }

    function test_funding_capsAfterApplyingFundingRateMultiplier() public {
        vm.prank(OWNER);
        fundingModule.setFundingRateMultiplier(10e18);

        int88 result = fundingModule.funding(
            _spots(100e18), PricePair({ammPrice: _q96Price(101e18), index: _q96Price(100e18)}), _q96Price(100e18)
        );

        assertEq(result, int88(5e18));
    }

    function test_funding_capsPositiveSpreadAtMaxPercentOfSpotIndex() public view {
        int88 result = fundingModule.funding(
            _spots(100e18), PricePair({ammPrice: _q96Price(125e18), index: _q96Price(100e18)}), _q96Price(100e18)
        );

        assertEq(result, int88(5e18));
    }

    function test_funding_capsNegativeSpreadAtMaxPercentOfSpotIndex() public view {
        int88 result = fundingModule.funding(
            _spots(100e18), PricePair({ammPrice: _q96Price(75e18), index: _q96Price(100e18)}), _q96Price(100e18)
        );

        assertEq(result, -int88(5e18));
    }

    function test_funding_capTracksSpotIndex() public {
        fundingModule = new Funding(OWNER, 0.1e18, FUNDING_RATE_MULTIPLIER);

        int88 result = fundingModule.funding(
            _spots(20e18), PricePair({ammPrice: _q96Price(50e18), index: _q96Price(10e18)}), _q96Price(100e18)
        );

        assertEq(result, int88(2e18));
    }

    function test_funding_capIgnoresMarkPrice() public view {
        int88 above = fundingModule.funding(
            _spots(100e18), PricePair({ammPrice: _q96Price(125e18), index: _q96Price(100e18)}), _q96Price(110e18)
        );
        int88 below = fundingModule.funding(
            _spots(100e18), PricePair({ammPrice: _q96Price(75e18), index: _q96Price(100e18)}), _q96Price(90e18)
        );

        assertEq(above, int88(5e18), "a mark above the index does not raise the cap");
        assertEq(below, -int88(5e18), "a mark below the index does not lower the cap");
    }

    function testFuzz_funding_neverExceedsIndexBasedCap(uint128 index, uint128 emaAmm, uint128 emaIndex) public view {
        int256 result = fundingModule.funding(
            PricePair({ammPrice: 0, index: index}), PricePair({ammPrice: emaAmm, index: emaIndex}), type(uint128).max
        );
        uint256 absoluteResult = result < 0 ? uint256(-result) : uint256(result);
        uint256 expectedCap = uint256(index) * MAX_FUNDING_PER_DAY_PERCENT / Q96;
        if (expectedCap > MAX_FUNDING) expectedCap = MAX_FUNDING;

        assertLe(absoluteResult, expectedCap, "funding exceeded index-based cap");
    }

    function test_funding_saturatesUnrepresentableCapAtInt88Max() public view {
        int88 result = fundingModule.funding(
            PricePair({ammPrice: 0, index: type(uint128).max}),
            PricePair({ammPrice: type(uint128).max, index: 0}),
            type(uint128).max
        );

        assertEq(result, type(int88).max);
    }

    /// @dev Expected values were computed independently with 85-digit Decimal exponential integration.
    function test_accruedFunding_matchesIndependentReferenceAcrossCapRegimes() public view {
        _assertIntegral(101, 100, 60, 4 hours, 55019557301572456662183298);
        _assertIntegral(100, 110, 60, 1 hours, 16421452659060081220035536600);
        _assertIntegral(110, 100, 60, 1 hours, 465781041604068788002379930);
        _assertIntegral(110, 90, 60, 1 hours, -16099616023599987244180482241);
        _assertIntegral(90, 110, 60, 1 hours, 16099616023599987244180482241);
        _assertIntegral(101, 100, type(uint24).max, 1, 916992594364363452936639);
    }

    function test_accruedFunding_maxMultiplierPreservesTinyCrossing() public {
        fundingModule = new Funding(OWNER, 0.05e18, Q96);
        _assertIntegral(101, 100, 60, 4 hours, 6736088346595311406047909084);
    }

    function test_accruedFunding_crossingBelowWadPrecision() public {
        fundingModule = new Funding(OWNER, 1, Q96);
        PricePair memory start = PricePair(uint128(101 * Q96), uint128(100 * Q96));
        PricePair memory spot = PricePair(uint128(100 * Q96), uint128(100 * Q96));
        assertApproxEqAbs(_accrue(spot, start, 60, 4 hours), 346276363021, 10, "sub-WAD crossing reference");
    }

    function test_accruedFunding_tinyCapAndRapidSignChange() public {
        fundingModule = new Funding(OWNER, 1e12, Q96);
        PricePair memory start = PricePair(uint128(1e6 * Q96), uint128(Q96));
        PricePair memory spot = PricePair(uint128(Q96), uint128(1e6 * Q96));
        // In this near-step curve the uncapped portion lasts less than 3e-17 seconds.
        assertApproxEqAbs(_accrue(spot, start, 1, 1), 354229078948502420240034, 1e8, "rapid sign change");
    }

    function test_accruedFunding_lateCheckpointRetainsEconomicEmaTail() public {
        fundingModule = new Funding(OWNER, 0.05e18, Q96);
        uint256 window = type(uint24).max;
        PricePair memory start = PricePair(uint128(1e6 * Q96), uint128(100 * Q96));
        PricePair memory spot = PricePair(uint128(100 * Q96), uint128(100 * Q96));
        int256 whole = _accrue(spot, start, window, 80 * window);
        PricePair memory middle = FundingReference.checkpoint(start, spot, window, 42 * window);
        int256 tail = _accrue(spot, middle, window, 38 * window);
        assertGt(tail, int256(8 * Q96), "tail is economically material");
        assertApproxEqAbs(whole, 2946268315465380286628904379701565, 1e16, "long-window reference");
        assertApproxEqAbs(whole, _accrue(spot, start, window, 42 * window) + tail, 1e16, "late checkpoint");
    }

    function test_accruedFunding_zeroAndFlatPaths() public {
        PricePair memory spot = PricePair(110 * uint128(Q96), 100 * uint128(Q96));
        assertEq(_accrue(spot, spot, 60, 1 days), int256(5 * Q96));
        assertEq(_accrue(spot, spot, 1, type(uint40).max), int256(5 * Q96 * type(uint40).max / 86400));
        assertEq(_accrue(spot, spot, 60, 0), 0);
        vm.prank(OWNER);
        fundingModule.setMaxFundingPerDayPercent(0);
        assertEq(_accrue(spot, spot, 60, type(uint40).max), 0);
        vm.prank(OWNER);
        fundingModule.setMaxFundingPerDayPercent(0.05e18);
        vm.prank(OWNER);
        fundingModule.setFundingRateMultiplier(0);
        assertEq(_accrue(spot, spot, 60, type(uint40).max), 0);
    }

    function _assertIntegral(uint128 emaAmm, uint128 spotAmm, uint256 window, uint256 dt, int256 expected)
        internal
        view
    {
        PricePair memory spot = PricePair(spotAmm * uint128(Q96), 100 * uint128(Q96));
        PricePair memory start = PricePair(emaAmm * uint128(Q96), 100 * uint128(Q96));
        assertApproxEqAbs(_accrue(spot, start, window, dt), expected, 1e14, "independent integral");
    }

    function _accrue(PricePair memory spot, PricePair memory start, uint256 window, uint256 dt)
        internal
        view
        returns (int256)
    {
        return fundingModule.accruedFunding(spot, start, window, dt, FundingReference.decay(window, dt));
    }

    function _spots(uint256 index) internal pure returns (PricePair memory) {
        return PricePair({ammPrice: 0, index: _q96Price(index)});
    }

    function _q96Price(uint256 wadPrice) internal pure returns (uint128) {
        return (wadPrice * Q96 / WAD).toUint128();
    }
}
