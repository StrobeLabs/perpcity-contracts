// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {FundingReference} from "../../utils/FundingReference.sol";
import {Test} from "forge-std/Test.sol";
import {Funding} from "src/modules/Funding.sol";
import {PricePair} from "src/libraries/Structs.sol";
import {WAD, INT_Q96, Q96, ONE_DAY, MIN_INDEX_X96, MAX_INDEX_X96} from "src/libraries/Constants.sol";

contract FundingFuzzTest is Test {
    Funding internal fundingModule;

    uint128 internal constant MAX_PRICE = uint128(uint256(2 ** 95) - 1);
    /// @dev With a 100%/day cap and mark == MAX_PRICE, |emaAmm - emaIndex| <= mark keeps the clamp inactive, so
    /// the module reduces to the raw WAD-scaled spread.
    uint256 internal constant MARK = MAX_PRICE;

    function setUp() public {
        fundingModule = new Funding(address(this), WAD, WAD);
    }

    function _spot() internal pure returns (PricePair memory) {
        return PricePair({ammPrice: 0, index: MAX_PRICE});
    }

    function testFuzz_funding_zeroAtParity(uint128 ema) public view {
        ema = uint128(bound(uint256(ema), 0, MAX_PRICE));
        int88 result = fundingModule.funding(_spot(), PricePair({ammPrice: ema, index: ema}), MARK);
        assertEq(result, int88(0), "funding non-zero at parity");
    }

    function testFuzz_funding_signMatchesDifference(uint128 emaAmm, uint128 emaIndex) public view {
        emaAmm = uint128(bound(uint256(emaAmm), 0, MAX_PRICE));
        emaIndex = uint128(bound(uint256(emaIndex), 0, MAX_PRICE));

        int88 result = fundingModule.funding(_spot(), PricePair({ammPrice: emaAmm, index: emaIndex}), MARK);

        if (emaAmm > emaIndex) assertGe(result, int88(0), "expected non-negative funding when amm > index");
        else if (emaAmm < emaIndex) assertLe(result, int88(0), "expected non-positive funding when amm < index");
        else assertEq(result, int88(0), "expected zero funding at parity");
    }

    function testFuzz_funding_matchesFormula(uint128 emaAmm, uint128 emaIndex) public view {
        emaAmm = uint128(bound(uint256(emaAmm), 0, MAX_PRICE));
        emaIndex = uint128(bound(uint256(emaIndex), 0, MAX_PRICE));

        int88 result = fundingModule.funding(_spot(), PricePair({ammPrice: emaAmm, index: emaIndex}), MARK);

        int256 diff = int256(uint256(emaAmm)) - int256(uint256(emaIndex));
        int256 expected = (diff * int256(WAD)) / INT_Q96;
        assertEq(int256(result), expected, "funding does not match formula");
    }

    function testFuzz_funding_monotoneInAmmPrice(uint128 emaAmmLo, uint128 bump, uint128 emaIndex) public view {
        emaAmmLo = uint128(bound(uint256(emaAmmLo), 0, MAX_PRICE / 2));
        bump = uint128(bound(uint256(bump), 0, MAX_PRICE / 2));
        emaIndex = uint128(bound(uint256(emaIndex), 0, MAX_PRICE));

        uint128 emaAmmHi = emaAmmLo + bump;

        int88 lo = fundingModule.funding(_spot(), PricePair({ammPrice: emaAmmLo, index: emaIndex}), MARK);
        int88 hi = fundingModule.funding(_spot(), PricePair({ammPrice: emaAmmHi, index: emaIndex}), MARK);

        assertGe(hi, lo, "funding not monotone in emaAmmPrice");
    }

    /// forge-config: ci.fuzz.runs = 25000
    function testFuzz_accruedFunding_additiveAtAllSupportedMultipliers(
        uint128 startAmm,
        uint128 startIndex,
        uint128 spotAmm,
        uint128 spotIndex,
        uint96 multiplier,
        uint64 percent,
        uint24 window,
        uint40 dt,
        uint40 split
    ) public {
        PricePair memory start = PricePair(
            uint128(bound(startAmm, MIN_INDEX_X96, MAX_INDEX_X96)),
            uint128(bound(startIndex, MIN_INDEX_X96, MAX_INDEX_X96))
        );
        PricePair memory spot = PricePair(
            uint128(bound(spotAmm, MIN_INDEX_X96, MAX_INDEX_X96)),
            uint128(bound(spotIndex, MIN_INDEX_X96, MAX_INDEX_X96))
        );
        fundingModule.setFundingRateMultiplier(bound(multiplier, 0, Q96));
        fundingModule.setMaxFundingPerDayPercent(bound(percent, 0, WAD));
        uint256 w = bound(window, 1, type(uint24).max);
        uint256 duration = bound(dt, 2, 80 * w);
        uint256 first = bound(split, 1, duration - 1);
        PricePair memory middle = FundingReference.checkpoint(start, spot, w, first);
        int256 whole = _integral(spot, start, w, duration);
        int256 parts = _integral(spot, start, w, first) + _integral(spot, middle, w, duration - first);
        uint256 cap = uint256(spot.index) * fundingModule.maxFundingPerDayPercent() / Q96;
        // Error is scaled by the capped payment, never by the arbitrarily large uncapped rate.
        uint256 paymentBound = cap * (duration + w) * Q96 / (WAD * ONE_DAY);
        uint256 rateAtomBound = 8 * (duration + w) * Q96 / (WAD * ONE_DAY);
        assertApproxEqAbs(whole, parts, paymentBound / 1e12 + rateAtomBound + 4, "additive funding");
        uint256 maximum = cap * duration * Q96 / (WAD * ONE_DAY);
        assertLe(uint256(whole < 0 ? -whole : whole), maximum, "integral respects cap");
    }

    function _integral(PricePair memory spot, PricePair memory start, uint256 window, uint256 dt)
        private
        view
        returns (int256)
    {
        return fundingModule.accruedFunding(spot, start, window, dt, FundingReference.decay(window, dt));
    }
}
