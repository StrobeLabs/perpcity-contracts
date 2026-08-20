// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {Funding} from "../../../src/modules/Funding.sol";
import {IFunding} from "../../../src/interfaces/modules/IFunding.sol";
import {PricePair} from "../../../src/libraries/Structs.sol";
import {Q96, WAD} from "../../../src/libraries/Constants.sol";
import {Ownable} from "@solady/src/auth/Ownable.sol";
import {SafeCastLib} from "@solady/src/utils/SafeCastLib.sol";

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
        vm.expectRevert(IFunding.MaxFundingPerDayPercentTooHigh.selector);
        new Funding(OWNER, WAD + 1, FUNDING_RATE_MULTIPLIER);
    }

    function test_constructor_revertsWhenFundingRateMultiplierTooHigh() public {
        vm.expectRevert(IFunding.FundingRateMultiplierTooHigh.selector);
        new Funding(OWNER, MAX_FUNDING_PER_DAY_PERCENT, uint256(type(uint128).max) + 1);
    }

    function test_setMaxFundingPerDayPercent_updatesValue() public {
        vm.expectEmit(address(fundingModule));
        emit IFunding.MaxFundingPerDayPercentSet(0.1e18);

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
        vm.expectRevert(IFunding.MaxFundingPerDayPercentTooHigh.selector);
        fundingModule.setMaxFundingPerDayPercent(WAD + 1);
    }

    function test_setFundingRateMultiplier_updatesValue() public {
        vm.expectEmit(address(fundingModule));
        emit IFunding.FundingRateMultiplierSet(2e18);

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
        vm.expectRevert(IFunding.FundingRateMultiplierTooHigh.selector);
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

    function test_funding_capsPositiveSpreadAtMaxPercentOfCurrentMark() public view {
        int88 result = fundingModule.funding(
            _spots(100e18), PricePair({ammPrice: _q96Price(125e18), index: _q96Price(100e18)}), _q96Price(100e18)
        );

        assertEq(result, int88(5e18));
    }

    function test_funding_capsNegativeSpreadAtMaxPercentOfCurrentMark() public view {
        int88 result = fundingModule.funding(
            _spots(100e18), PricePair({ammPrice: _q96Price(75e18), index: _q96Price(100e18)}), _q96Price(100e18)
        );

        assertEq(result, -int88(5e18));
    }

    function test_funding_capTracksCurrentMarkPrice() public {
        fundingModule = new Funding(OWNER, 0.1e18, FUNDING_RATE_MULTIPLIER);

        int88 result = fundingModule.funding(
            _spots(100e18), PricePair({ammPrice: _q96Price(50e18), index: _q96Price(10e18)}), _q96Price(20e18)
        );

        assertEq(result, int88(2e18));
    }

    function test_funding_capUsesMarkAboveAmmPrice() public view {
        int88 result = fundingModule.funding(
            _spots(100e18), PricePair({ammPrice: _q96Price(125e18), index: _q96Price(100e18)}), _q96Price(110e18)
        );

        assertEq(result, int88(5.5e18));
    }

    function test_funding_capUsesMarkBelowAmmPrice() public view {
        int88 result = fundingModule.funding(
            _spots(100e18), PricePair({ammPrice: _q96Price(75e18), index: _q96Price(100e18)}), _q96Price(90e18)
        );

        assertEq(result, -int88(4.5e18));
    }

    function testFuzz_funding_neverExceedsMarkBasedCap(uint128 markPrice, uint128 emaAmm, uint128 emaIndex)
        public
        view
    {
        int256 result = fundingModule.funding(_spots(0), PricePair({ammPrice: emaAmm, index: emaIndex}), markPrice);
        uint256 absoluteResult = result < 0 ? uint256(-result) : uint256(result);
        uint256 expectedCap = uint256(markPrice) * MAX_FUNDING_PER_DAY_PERCENT / Q96;
        if (expectedCap > MAX_FUNDING) expectedCap = MAX_FUNDING;

        assertLe(absoluteResult, expectedCap, "funding exceeded mark-based cap");
    }

    function test_funding_saturatesUnrepresentableCapAtInt88Max() public view {
        int88 result =
            fundingModule.funding(_spots(0), PricePair({ammPrice: type(uint128).max, index: 0}), type(uint128).max);

        assertEq(result, type(int88).max);
    }

    function _spots(uint256 ammPrice) internal pure returns (PricePair memory) {
        return PricePair({ammPrice: _q96Price(ammPrice), index: 0});
    }

    function _q96Price(uint256 wadPrice) internal pure returns (uint128) {
        return (wadPrice * Q96 / WAD).toUint128();
    }
}
