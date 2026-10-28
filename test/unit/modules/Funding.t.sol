// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { Ownable } from "solady/src/auth/Ownable.sol";
import { SafeCastLib } from "solady/src/utils/SafeCastLib.sol";
import { Q96, WAD } from "src/libraries/Constants.sol";
import { PricePair } from "src/libraries/Structs.sol";
import { Funding } from "src/modules/Funding.sol";

import { Defaults } from "../../utils/Defaults.sol";

contract FundingTest is Defaults {
    using SafeCastLib for uint256;

    uint256 internal constant NEW_MAX_FUNDING_PER_DAY_PERCENT = 0.1e18;
    uint256 internal constant NEW_FUNDING_RATE_MULTIPLIER = 2e18;

    Funding internal fundingModule;

    function setUp() public {
        createUsers();
        fundingModule = new Funding(users.owner, MAX_FUNDING_PER_DAY_PERCENT, FUNDING_RATE_MULTIPLIER);
    }

    // Reverts

    function test_constructor_Reverts_MaxFundingPerDayPercentTooHigh() public {
        vm.expectRevert(Funding.MaxFundingPerDayPercentTooHigh.selector);
        new Funding(users.owner, WAD + 1, FUNDING_RATE_MULTIPLIER);
    }

    function test_constructor_Reverts_FundingRateMultiplierTooHigh() public {
        vm.expectRevert(Funding.FundingRateMultiplierTooHigh.selector);
        new Funding(users.owner, MAX_FUNDING_PER_DAY_PERCENT, uint256(type(uint128).max) + 1);
    }

    function test_setMaxFundingPerDayPercent_Reverts_Unauthorized() public {
        vm.expectRevert(Ownable.Unauthorized.selector);
        vm.prank(users.attacker);
        fundingModule.setMaxFundingPerDayPercent(NEW_MAX_FUNDING_PER_DAY_PERCENT);
    }

    function test_setMaxFundingPerDayPercent_Reverts_MaxFundingPerDayPercentTooHigh() public {
        vm.prank(users.owner);
        vm.expectRevert(Funding.MaxFundingPerDayPercentTooHigh.selector);
        fundingModule.setMaxFundingPerDayPercent(WAD + 1);
    }

    function test_setFundingRateMultiplier_Reverts_Unauthorized() public {
        vm.expectRevert(Ownable.Unauthorized.selector);
        vm.prank(users.attacker);
        fundingModule.setFundingRateMultiplier(NEW_FUNDING_RATE_MULTIPLIER);
    }

    function test_setFundingRateMultiplier_Reverts_FundingRateMultiplierTooHigh() public {
        vm.prank(users.owner);
        vm.expectRevert(Funding.FundingRateMultiplierTooHigh.selector);
        fundingModule.setFundingRateMultiplier(uint256(type(uint128).max) + 1);
    }

    // Happy paths

    function test_constructor_SetsOwnerAndFundingParameters() public view {
        assertEq(fundingModule.owner(), users.owner);
        assertEq(fundingModule.maxFundingPerDayPercent(), MAX_FUNDING_PER_DAY_PERCENT);
        assertEq(fundingModule.fundingRateMultiplier(), FUNDING_RATE_MULTIPLIER);
    }

    function test_setMaxFundingPerDayPercent_UpdatesValue() public {
        vm.expectEmit(address(fundingModule));
        emit Funding.MaxFundingPerDayPercentSet(NEW_MAX_FUNDING_PER_DAY_PERCENT);

        vm.prank(users.owner);
        fundingModule.setMaxFundingPerDayPercent(NEW_MAX_FUNDING_PER_DAY_PERCENT);

        assertEq(fundingModule.maxFundingPerDayPercent(), NEW_MAX_FUNDING_PER_DAY_PERCENT);
        assertEq(fundingModule.fundingRateMultiplier(), FUNDING_RATE_MULTIPLIER, "cap setter changed multiplier");
        assertEq(
            fundingModule.funding(_spots(100e18), PricePair(_q96Price(101e18), _q96Price(100e18)), _q96Price(100e18)),
            int88(1e18),
            "cap setter changed an uncapped quote"
        );
    }

    function test_setFundingRateMultiplier_UpdatesValue() public {
        vm.expectEmit(address(fundingModule));
        emit Funding.FundingRateMultiplierSet(NEW_FUNDING_RATE_MULTIPLIER);

        vm.prank(users.owner);
        fundingModule.setFundingRateMultiplier(NEW_FUNDING_RATE_MULTIPLIER);

        assertEq(fundingModule.fundingRateMultiplier(), NEW_FUNDING_RATE_MULTIPLIER);
        assertEq(fundingModule.maxFundingPerDayPercent(), MAX_FUNDING_PER_DAY_PERCENT, "multiplier setter changed cap");
        assertEq(
            fundingModule.funding(_spots(100e18), PricePair(_q96Price(125e18), _q96Price(100e18)), _q96Price(100e18)),
            int88(5e18),
            "multiplier setter changed a saturated quote"
        );
    }

    function test_setters_FollowCurrentOwnerAndKeepQuotesOnRejectedWrites() public {
        vm.prank(users.owner);
        fundingModule.transferOwnership(users.perpOwner);
        vm.startPrank(users.owner);
        vm.expectRevert(Ownable.Unauthorized.selector);
        fundingModule.setMaxFundingPerDayPercent(NEW_MAX_FUNDING_PER_DAY_PERCENT);
        vm.expectRevert(Ownable.Unauthorized.selector);
        fundingModule.setFundingRateMultiplier(NEW_FUNDING_RATE_MULTIPLIER);
        vm.stopPrank();
        assertEq(fundingModule.maxFundingPerDayPercent(), MAX_FUNDING_PER_DAY_PERCENT);
        assertEq(fundingModule.fundingRateMultiplier(), FUNDING_RATE_MULTIPLIER);
        assertEq(
            fundingModule.funding(_spots(100e18), PricePair(_q96Price(101e18), _q96Price(100e18)), _q96Price(100e18)),
            int88(1e18)
        );

        vm.startPrank(users.perpOwner);
        fundingModule.setMaxFundingPerDayPercent(WAD);
        fundingModule.setFundingRateMultiplier(type(uint128).max);
        vm.stopPrank();
        assertEq(fundingModule.maxFundingPerDayPercent(), WAD);
        assertEq(fundingModule.fundingRateMultiplier(), type(uint128).max);
        assertEq(fundingModule.funding(_spots(0), PricePair(0, 0), type(uint128).max), 0, "zero spread changed");
    }

    function test_funding_ReturnsEmaSpreadWhenBelowCap() public view {
        int88 result = fundingModule.funding(
            _spots(100e18), PricePair({ ammPrice: _q96Price(101e18), index: _q96Price(100e18) }), _q96Price(100e18)
        );

        assertEq(result, int88(1e18));
    }

    function test_funding_AppliesFundingRateMultiplier() public {
        vm.prank(users.owner);
        fundingModule.setFundingRateMultiplier(NEW_FUNDING_RATE_MULTIPLIER);

        int88 result = fundingModule.funding(
            _spots(100e18), PricePair({ ammPrice: _q96Price(101e18), index: _q96Price(100e18) }), _q96Price(100e18)
        );

        assertEq(result, int88(2e18));
    }

    function test_funding_CapsAfterApplyingFundingRateMultiplier() public {
        vm.prank(users.owner);
        fundingModule.setFundingRateMultiplier(10e18);

        int88 result = fundingModule.funding(
            _spots(100e18), PricePair({ ammPrice: _q96Price(101e18), index: _q96Price(100e18) }), _q96Price(100e18)
        );

        assertEq(result, int88(5e18));
    }

    function test_funding_CapsPositiveSpreadAtMaxPercentOfCurrentMark() public view {
        int88 result = fundingModule.funding(
            _spots(100e18), PricePair({ ammPrice: _q96Price(125e18), index: _q96Price(100e18) }), _q96Price(100e18)
        );

        assertEq(result, int88(5e18));
    }

    function test_funding_CapsNegativeSpreadAtMaxPercentOfCurrentMark() public view {
        int88 result = fundingModule.funding(
            _spots(100e18), PricePair({ ammPrice: _q96Price(75e18), index: _q96Price(100e18) }), _q96Price(100e18)
        );

        assertEq(result, -int88(5e18));
    }

    function test_funding_CapTracksCurrentMarkPrice() public {
        fundingModule = new Funding(users.owner, 0.1e18, FUNDING_RATE_MULTIPLIER);

        int88 result = fundingModule.funding(
            _spots(100e18), PricePair({ ammPrice: _q96Price(50e18), index: _q96Price(10e18) }), _q96Price(20e18)
        );

        assertEq(result, int88(2e18));
    }

    function test_funding_CapUsesMarkAboveAmmPrice() public view {
        int88 result = fundingModule.funding(
            _spots(100e18), PricePair({ ammPrice: _q96Price(125e18), index: _q96Price(100e18) }), _q96Price(110e18)
        );

        assertEq(result, int88(5.5e18));
    }

    function test_funding_CapUsesMarkBelowAmmPrice() public view {
        int88 result = fundingModule.funding(
            _spots(100e18), PricePair({ ammPrice: _q96Price(75e18), index: _q96Price(100e18) }), _q96Price(90e18)
        );

        assertEq(result, -int88(4.5e18));
    }

    function test_funding_SaturatesUnrepresentableCapAtInt88Max() public view {
        int88 result =
            fundingModule.funding(_spots(0), PricePair({ ammPrice: type(uint128).max, index: 0 }), type(uint128).max);

        assertEq(result, type(int88).max);
    }

    // Helpers

    function _spots(uint256 ammPrice) internal pure returns (PricePair memory) {
        return PricePair({ ammPrice: _q96Price(ammPrice), index: 0 });
    }

    function _q96Price(uint256 wadPrice) internal pure returns (uint128) {
        return (wadPrice * Q96 / WAD).toUint128();
    }
}
