// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {Funding} from "src/modules/Funding.sol";
import {PricePair} from "src/libraries/Structs.sol";
import {Q96, WAD, INT_Q96} from "src/libraries/Constants.sol";
import {FixedPointMathLib} from "@solady/src/utils/FixedPointMathLib.sol";

contract FundingFuzzTest is Test {
    Funding internal fundingModule;

    uint128 internal constant MAX_PRICE = uint128(uint256(2 ** 95) - 1);
    /// @dev The cap reads the spot index, so any mark works.
    uint256 internal constant MARK = MAX_PRICE;

    function setUp() public {
        fundingModule = new Funding(address(this), WAD, WAD);
    }

    /// @dev With a 100%/day cap and the spot index at MAX_PRICE, |emaAmm - emaIndex| <= index keeps the clamp
    /// inactive, so the module reduces to the raw WAD-scaled spread.
    function _spot() internal pure returns (PricePair memory) {
        return PricePair({ammPrice: 0, index: MAX_PRICE});
    }

    /// @dev Spreads around this index stay within a uint128 price.
    uint128 internal constant BASE_INDEX = uint128(2 ** 95);
    int256 internal constant MAX_SPREAD = int256(2 ** 94);

    /// @dev What accrual relies on: splitting an interval anywhere must not change the funding charged over it, cap
    /// crossings included.
    /// forge-config: default.fuzz.runs = 256
    /// forge-config: ci.fuzz.runs = 20000
    function testFuzz_averageFunding_additiveOverSplitIntervals(
        uint256 pct,
        uint256 multiplier,
        int256 spreadStart,
        int256 spreadEnd,
        uint256 window,
        uint256 dt,
        uint256 split
    ) public {
        pct = _bound(pct, 0, WAD);
        multiplier = _bound(multiplier, 0, 100e18);
        fundingModule.setMaxFundingPerDayPercent(pct);
        fundingModule.setFundingRateMultiplier(multiplier);
        window = _bound(window, 1 minutes, 30 days);
        dt = _bound(dt, 2, 30 days);
        split = _bound(split, 1, dt - 1);

        spreadStart = _bound(spreadStart, -MAX_SPREAD, MAX_SPREAD);
        spreadEnd = _bound(spreadEnd, -MAX_SPREAD, MAX_SPREAD);
        PricePair memory spots = _pairAt(spreadEnd);
        PricePair memory start = _pairAt(spreadStart);
        PricePair memory atSplit =
            _blend(start, spots, uint256(FixedPointMathLib.expWad(-int256(split * WAD / window))));

        int256 whole = fundingModule.averageFunding(spots, start, window, dt) * int256(dt);
        int256 first = fundingModule.averageFunding(spots, start, window, split) * int256(split);
        int256 second = fundingModule.averageFunding(spots, atSplit, window, dt - split) * int256(dt - split);

        // Truncating each average costs a rate unit per second. The WAD decay factors are good to about 1e-18, which
        // the averaging scales by window / dt: about 1e-18 of the multiplied spread range per window second.
        uint256 rateRange = FixedPointMathLib.dist(spreadStart, spreadEnd) * multiplier / Q96;
        uint256 tolerance = 4 * dt + rateRange * (window + dt) / 1e17;
        assertApproxEqAbs(whole, first + second, tolerance, "funding depends on where the interval is split");
    }

    /// forge-config: default.fuzz.runs = 256
    /// forge-config: ci.fuzz.runs = 20000
    function testFuzz_averageFunding_neverExceedsCap(
        uint256 pct,
        uint256 multiplier,
        int256 spreadStart,
        int256 spreadEnd,
        uint256 window,
        uint256 dt
    ) public {
        pct = _bound(pct, 0, WAD);
        fundingModule.setMaxFundingPerDayPercent(pct);
        fundingModule.setFundingRateMultiplier(_bound(multiplier, 0, type(uint128).max));
        PricePair memory spots = _pairAt(_bound(spreadEnd, -MAX_SPREAD, MAX_SPREAD));
        PricePair memory start = _pairAt(_bound(spreadStart, -MAX_SPREAD, MAX_SPREAD));

        int256 result =
            fundingModule.averageFunding(spots, start, _bound(window, 1 minutes, 30 days), _bound(dt, 1, 30 days));

        uint256 cap = uint256(BASE_INDEX) * pct / Q96;
        assertLe(FixedPointMathLib.abs(result), cap, "average exceeded the cap");
    }

    function _pairAt(int256 spread) internal pure returns (PricePair memory) {
        return PricePair({ammPrice: uint128(uint256(int256(uint256(BASE_INDEX)) + spread)), index: BASE_INDEX});
    }

    /// @dev The EMAs at decay factor `prevWeight` (WAD), as a checkpoint stores them.
    function _blend(PricePair memory prev, PricePair memory spot, uint256 prevWeight)
        internal
        pure
        returns (PricePair memory)
    {
        return PricePair({
            ammPrice: uint128((prev.ammPrice * prevWeight + spot.ammPrice * (WAD - prevWeight)) / WAD),
            index: uint128((prev.index * prevWeight + spot.index * (WAD - prevWeight)) / WAD)
        });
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
}
