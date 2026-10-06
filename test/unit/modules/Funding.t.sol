// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {Funding} from "src/modules/Funding.sol";
import {PricePair} from "src/libraries/Structs.sol";
import {Q96, WAD} from "src/libraries/Constants.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";

contract FundingTest is Test {
    using SafeCastLib for uint256;

    address internal constant OWNER = address(0xA11CE);
    uint256 internal constant MAX_FUNDING_PER_DAY_PERCENT = 0.05e18;
    uint256 internal constant FUNDING_RATE_MULTIPLIER = 1e18;
    uint256 internal constant MAX_FUNDING = uint256(uint88(type(int88).max));

    uint256 internal constant WINDOW = 1 hours;
    uint256 internal constant INTERVAL = 4 hours;
    /// @dev With the 5% cap on this spot index, the rate caps at a 5 USD spread.
    uint256 internal constant INDEX = 100e18;
    int256 internal constant CAP = 5e18;
    uint256 internal constant RIEMANN_STEPS = 4096;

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
        new Funding(OWNER, MAX_FUNDING_PER_DAY_PERCENT, uint256(type(uint128).max) + 1);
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
        fundingModule.setFundingRateMultiplier(uint256(type(uint128).max) + 1);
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

    /*//////////////////////////////////////////////////////////////////////////
                                  AVERAGE FUNDING
    //////////////////////////////////////////////////////////////////////////*/

    function test_averageFunding_flatPathReturnsInstantaneousRate() public view {
        assertEq(_average(1e18, 1e18, INTERVAL), 1e18, "uncapped");
        assertEq(_average(7e18, 7e18, INTERVAL), CAP, "capped above");
        assertEq(_average(-7e18, -7e18, INTERVAL), -CAP, "capped below");
    }

    function test_averageFunding_uncappedPathMatchesClosedForm() public view {
        assertApproxEqAbs(_average(0, 4e18, INTERVAL), _closedForm(0, 4e18, INTERVAL), 2, "rising");
        assertApproxEqAbs(_average(4e18, 0, INTERVAL), _closedForm(4e18, 0, INTERVAL), 2, "falling");
        assertApproxEqAbs(_average(-3e18, 2e18, INTERVAL), _closedForm(-3e18, 2e18, INTERVAL), 2, "through parity");
    }

    function test_averageFunding_risingThroughCapMatchesRiemannSum() public view {
        _assertMatchesRiemann(0, 8e18);
    }

    function test_averageFunding_fallingThroughCapMatchesRiemannSum() public view {
        _assertMatchesRiemann(8e18, 0);
    }

    function test_averageFunding_crossingBothCapsMatchesRiemannSum() public view {
        _assertMatchesRiemann(-8e18, 8e18);
        _assertMatchesRiemann(8e18, -8e18);
    }

    function test_averageFunding_capReachedAfterIntervalIsIgnored() public view {
        // 8 * (1 - e^(-1/2)) is about 3.15 USD, so the cap is not reached within half a window.
        int256 result = _average(0, 8e18, 30 minutes);
        assertApproxEqAbs(result, _closedForm(0, 8e18, 30 minutes), 2);
        assertLt(result, CAP);
    }

    function test_averageFunding_pathStartingOnCapStaysCapped() public view {
        assertEq(_average(5e18, 8e18, INTERVAL), CAP);
        assertEq(_average(-5e18, -8e18, INTERVAL), -CAP);
    }

    function test_averageFunding_longIdleIntervalApproachesSpotSpread() public view {
        // Thirty days at a ten-minute window: the decay factor underflows to zero and the average is 3 * (1 - W / dt).
        int256 result = fundingModule.averageFunding(_pair(3e18), _pair(0), 10 minutes, 30 days);
        assertApproxEqAbs(result, 3e18 - 3e18 * int256(10 minutes) / int256(30 days), 2);
    }

    function test_averageFunding_zeroMultiplierOrCapIsZero() public {
        vm.prank(OWNER);
        fundingModule.setFundingRateMultiplier(0);
        assertEq(_average(-8e18, 8e18, INTERVAL), 0, "zero multiplier");

        vm.startPrank(OWNER);
        fundingModule.setFundingRateMultiplier(WAD);
        fundingModule.setMaxFundingPerDayPercent(0);
        vm.stopPrank();
        assertEq(_average(-8e18, 8e18, INTERVAL), 0, "zero cap");
    }

    function test_averageFunding_revertsOnZeroInterval() public {
        vm.expectRevert(FixedPointMathLib.FullMulDivFailed.selector);
        fundingModule.averageFunding(_pair(1e18), _pair(0), WINDOW, 0);
    }

    /// @dev Average over an interval whose EMA spread starts at `startWad` USD and relaxes toward `endWad`.
    function _average(int256 startWad, int256 endWad, uint256 dt) internal view returns (int256) {
        return fundingModule.averageFunding(_pair(endWad), _pair(startWad), WINDOW, dt);
    }

    /// @dev Uncapped time average with a unit multiplier: end + (start - end) * W (1 - alpha) / dt.
    function _closedForm(int256 startWad, int256 endWad, uint256 dt) internal pure returns (int256) {
        int256 alpha = FixedPointMathLib.expWad(-int256(dt * WAD / WINDOW));
        int256 weight = int256(WINDOW) * (int256(WAD) - alpha) / int256(dt);
        return endWad + (startWad - endWad) * weight / int256(WAD);
    }

    function _assertMatchesRiemann(int256 startWad, int256 endWad) internal view {
        int256 actual = _average(startWad, endWad, INTERVAL);
        assertApproxEqRel(actual, _riemann(startWad, endWad), 1e13, "integral");
        // The rate at the interval's average EMAs, which a single touch charged before, misses the cap crossing.
        assertGt(_abs(actual - _rateAtAverageEmas(startWad, endWad)), _abs(actual) / 100, "cap crossing is material");
    }

    /// @dev Midpoint Riemann sum of the instantaneous rate along the EMA path.
    function _riemann(int256 startWad, int256 endWad) internal view returns (int256 sum) {
        PricePair memory spots = _pair(endWad);
        PricePair memory start = _pair(startWad);
        for (uint256 i; i < RIEMANN_STEPS; ++i) {
            uint256 tauWad = INTERVAL * WAD * (2 * i + 1) / (2 * RIEMANN_STEPS);
            uint256 decay = uint256(FixedPointMathLib.expWad(-int256(tauWad / WINDOW)));
            sum += fundingModule.funding(spots, _blend(start, spots, decay), 0);
        }
        return sum / int256(RIEMANN_STEPS);
    }

    function _rateAtAverageEmas(int256 startWad, int256 endWad) internal view returns (int256) {
        uint256 alpha = uint256(FixedPointMathLib.expWad(-int256(INTERVAL * WAD / WINDOW)));
        PricePair memory spots = _pair(endWad);
        return fundingModule.funding(spots, _blend(_pair(startWad), spots, (WAD - alpha) * WINDOW / INTERVAL), 0);
    }

    /// @dev The EMAs at decay factor `prevWeight` (WAD), as a checkpoint stores them.
    function _blend(PricePair memory prev, PricePair memory spot, uint256 prevWeight)
        internal
        pure
        returns (PricePair memory)
    {
        return PricePair({
            ammPrice: ((prev.ammPrice * prevWeight + spot.ammPrice * (WAD - prevWeight)) / WAD).toUint128(),
            index: ((prev.index * prevWeight + spot.index * (WAD - prevWeight)) / WAD).toUint128()
        });
    }

    /// @dev EMA or spot pair at `spreadWad` USD over the index.
    function _pair(int256 spreadWad) internal pure returns (PricePair memory) {
        return PricePair({ammPrice: _q96Price(uint256(int256(INDEX) + spreadWad)), index: _q96Price(INDEX)});
    }

    function _abs(int256 x) internal pure returns (uint256) {
        return x < 0 ? uint256(-x) : uint256(x);
    }

    function _spots(uint256 index) internal pure returns (PricePair memory) {
        return PricePair({ammPrice: 0, index: _q96Price(index)});
    }

    function _q96Price(uint256 wadPrice) internal pure returns (uint128) {
        return (wadPrice * Q96 / WAD).toUint128();
    }
}
