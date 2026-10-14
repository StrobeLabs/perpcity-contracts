// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Base} from "../../Base.sol";
import {Perp} from "src/Perp.sol";
import {IFunding} from "src/interfaces/modules/IFunding.sol";
import {PricePair, OpenMakerParams} from "src/libraries/Structs.sol";

contract FixedFragmentationFunding is IFunding {
    int88 internal immutable rate;

    constructor(int88 rate_) {
        rate = rate_;
    }

    function funding(PricePair memory, PricePair memory, uint256) external view returns (int88) {
        return rate;
    }
}

/// @dev Regression coverage for independently rounded V4 maker principal. Before the fractional
/// funding ledger, each fragment could retain an unfunded base atom and turn it into a funding claim.
contract FundingFragmentationTest is Base {
    uint256 internal constant FRAGMENTS = 8;
    uint128 internal constant FRAGMENT_LIQUIDITY = 40_000_000;
    uint128 internal constant FRAGMENT_MARGIN = 100e6;
    int88 internal constant LARGE_FUNDING_RATE = 1e24;

    Perp internal consolidated;
    Perp internal fragmented;
    uint256 internal consolidatedId;
    uint256[] internal fragmentedIds;

    function setUp() public override {
        super.setUp();
        consolidated = createPerp(modules);
        fragmented = createPerp(modules);

        consolidatedId =
            _openMaker(consolidated, FRAGMENT_LIQUIDITY * uint128(FRAGMENTS), FRAGMENT_MARGIN * uint128(FRAGMENTS));
        for (uint256 i; i < FRAGMENTS; ++i) {
            fragmentedIds.push(_openMaker(fragmented, FRAGMENT_LIQUIDITY, FRAGMENT_MARGIN));
        }
    }

    function test_fragmentedMakerFundingCannotCreateClaims_positiveFunding() public {
        _assertFundingCovered(LARGE_FUNDING_RATE);
    }

    function test_fragmentedMakerFundingCannotCreateClaims_negativeFunding() public {
        _assertFundingCovered(-LARGE_FUNDING_RATE);
    }

    function test_fragmentedFundingAfterSwapCannotCreateClaims_positiveFunding() public {
        _assertSwapFundingCovered(LARGE_FUNDING_RATE);
    }

    function test_fragmentedFundingAfterSwapCannotCreateClaims_negativeFunding() public {
        _assertSwapFundingCovered(-LARGE_FUNDING_RATE);
    }

    function _assertFundingCovered(int88 rate) internal {
        IFunding consolidatedFundingModule = new FixedFragmentationFunding(rate);
        IFunding fragmentedFundingModule = new FixedFragmentationFunding(rate);
        vm.prank(address(marketGovernor));
        consolidated.setFundingModule(consolidatedFundingModule);
        vm.prank(address(marketGovernor));
        fragmented.setFundingModule(fragmentedFundingModule);

        skip(1 days);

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

        IFunding consolidatedFundingModule = new FixedFragmentationFunding(rate);
        IFunding fragmentedFundingModule = new FixedFragmentationFunding(rate);
        vm.prank(address(marketGovernor));
        consolidated.setFundingModule(consolidatedFundingModule);
        vm.prank(address(marketGovernor));
        fragmented.setFundingModule(fragmentedFundingModule);

        skip(1 days);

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

    function _openMaker(Perp market, uint128 liquidity, uint128 margin) internal returns (uint256) {
        OpenMakerParams memory params = maker1Params();
        params.liquidity = liquidity;
        params.margin = margin;
        return openMaker(market, params);
    }
}
