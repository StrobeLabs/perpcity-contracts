// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { IPerp } from "src/interfaces/IPerp.sol";
import { Modules, OpenMakerParams } from "src/libraries/Structs.sol";
import { Base } from "./../../Base.sol";
import { SettableFunding } from "./../../mocks/Funding.sol";

/// @dev Regression coverage for independently rounded V4 maker principal. Before the fractional
/// funding ledger, each fragment could retain an unfunded base atom and turn it into a funding claim.
contract FundingFragmentationTest is Base {
    uint256 internal constant FRAGMENTS = 8;
    uint128 internal constant FRAGMENT_LIQUIDITY = 40_000_000;
    uint128 internal constant FRAGMENT_MARGIN = 100e6;
    int88 internal constant LARGE_FUNDING_RATE = 1e24;

    SettableFunding internal fixedFunding;
    IPerp internal consolidated;
    IPerp internal fragmented;
    uint256 internal consolidatedId;
    uint256[] internal fragmentedIds;

    function setUp() public override {
        super.setUp();
        fixedFunding = new SettableFunding();
        Modules memory m = modules;
        m.funding = fixedFunding;
        consolidated = createPerp(m);
        fragmented = createPerp(m);
        vm.label(address(fixedFunding), "fixedFunding");
        vm.label(address(consolidated), "consolidated");
        vm.label(address(fragmented), "fragmented");

        consolidatedId =
            _openMaker(consolidated, FRAGMENT_LIQUIDITY * uint128(FRAGMENTS), FRAGMENT_MARGIN * uint128(FRAGMENTS));
        for (uint256 i; i < FRAGMENTS; ++i) {
            fragmentedIds.push(_openMaker(fragmented, FRAGMENT_LIQUIDITY, FRAGMENT_MARGIN));
        }
    }

    // Happy paths

    function test_touch_FragmentedMakerFundingCannotCreateClaims_PositiveFunding() public {
        _assertFundingCovered(LARGE_FUNDING_RATE);
    }

    function test_touch_FragmentedMakerFundingCannotCreateClaims_NegativeFunding() public {
        _assertFundingCovered(-LARGE_FUNDING_RATE);
    }

    function test_touch_FragmentedFundingAfterSwapCannotCreateClaims_PositiveFunding() public {
        _assertSwapFundingCovered(LARGE_FUNDING_RATE);
    }

    function test_touch_FragmentedFundingAfterSwapCannotCreateClaims_NegativeFunding() public {
        _assertSwapFundingCovered(-LARGE_FUNDING_RATE);
    }

    // Helpers

    function _assertFundingCovered(int88 rate) internal {
        fixedFunding.setRate(rate);
        consolidated.touch();
        fragmented.touch();

        skip(1 days);
        consolidated.touch();
        fragmented.touch();
        assertNotEq(consolidated.cumulatives().fundingX96, 0, "funding interval must be accrued");
        assertNotEq(fragmented.cumulatives().fundingX96, 0, "funding interval must be accrued");

        int256 consolidatedFunding = consolidated.previewPosition(consolidatedId).pendingFunding;
        int256 fragmentedFunding;
        for (uint256 i; i < fragmentedIds.length; ++i) {
            fragmentedFunding += fragmented.previewPosition(fragmentedIds[i]).pendingFunding;
        }

        assertGe(consolidatedFunding, -1, "consolidated maker funding created a claim");
        assertGe(fragmentedFunding, -1, "fragmentation created uncovered funding claims");
        assertGe(fragmentedFunding, consolidatedFunding - 1, "fragmentation improved the receiver side");
    }

    function _assertSwapFundingCovered(int88 rate) internal {
        uint256 consolidatedTakerId = openTaker(consolidated, taker1Params());
        uint256 fragmentedTakerId = openTaker(fragmented, taker1Params());

        fixedFunding.setRate(rate);
        consolidated.touch();
        fragmented.touch();

        skip(1 days);
        consolidated.touch();
        fragmented.touch();
        assertNotEq(consolidated.cumulatives().fundingX96, 0, "funding interval must be accrued");
        assertNotEq(fragmented.cumulatives().fundingX96, 0, "funding interval must be accrued");

        assertNotEq(consolidated.previewPosition(consolidatedTakerId).pendingFunding, 0, "taker funds its raw exposure");
        assertNotEq(fragmented.previewPosition(fragmentedTakerId).pendingFunding, 0, "taker funds its raw exposure");
        int256 consolidatedFunding = consolidated.previewPosition(consolidatedId).pendingFunding
            + consolidated.previewPosition(consolidatedTakerId).pendingFunding;
        int256 fragmentedFunding = fragmented.previewPosition(fragmentedTakerId).pendingFunding;
        for (uint256 i; i < fragmentedIds.length; ++i) {
            fragmentedFunding += fragmented.previewPosition(fragmentedIds[i]).pendingFunding;
        }

        assertGe(consolidatedFunding, -1, "swap funding created a consolidated claim");
        assertGe(fragmentedFunding, -1, "swap funding created fragmented claims");
        assertGe(fragmentedFunding, consolidatedFunding - 1, "swap fragmentation improved the receiver side");
    }

    function _openMaker(IPerp _perp, uint128 liquidity, uint128 margin) internal returns (uint256) {
        OpenMakerParams memory params = maker1Params();
        params.liquidity = liquidity;
        params.margin = margin;
        return openMaker(_perp, params);
    }
}
