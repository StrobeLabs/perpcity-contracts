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
    /// @dev With a 100%/day cap and mark == MAX_PRICE, |emaAmm - emaIndex| <= mark keeps the clamp inactive, so
    /// the module reduces to the raw WAD-scaled spread.
    uint256 internal constant MARK = MAX_PRICE;
    uint256 internal constant MAX_FUNDING = uint256(uint88(type(int88).max));
    uint256 internal constant WINDOW = 1 hours;
    /// @dev Interval tests place spreads around this index so any spread within MAX_SPREAD fits a uint128 price.
    uint128 internal constant BASE_INDEX = uint128(2 ** 95);
    int256 internal constant MAX_SPREAD = int256(2 ** 94);

    function setUp() public {
        fundingModule = new Funding(address(this), WAD, WAD);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                 INSTANTANEOUS RATE
    //////////////////////////////////////////////////////////////////////////*/

    function testFuzz_funding_zeroAtParity(uint128 ema) public view {
        ema = uint128(bound(uint256(ema), 0, MAX_PRICE));
        int88 result = _instant(PricePair({ammPrice: ema, index: ema}));
        assertEq(result, int88(0), "funding non-zero at parity");
    }

    function testFuzz_funding_signMatchesDifference(uint128 emaAmm, uint128 emaIndex) public view {
        emaAmm = uint128(bound(uint256(emaAmm), 0, MAX_PRICE));
        emaIndex = uint128(bound(uint256(emaIndex), 0, MAX_PRICE));

        int88 result = _instant(PricePair({ammPrice: emaAmm, index: emaIndex}));

        if (emaAmm > emaIndex) assertGe(result, int88(0), "expected non-negative funding when amm > index");
        else if (emaAmm < emaIndex) assertLe(result, int88(0), "expected non-positive funding when amm < index");
        else assertEq(result, int88(0), "expected zero funding at parity");
    }

    function testFuzz_funding_matchesFormula(uint128 emaAmm, uint128 emaIndex) public view {
        emaAmm = uint128(bound(uint256(emaAmm), 0, MAX_PRICE));
        emaIndex = uint128(bound(uint256(emaIndex), 0, MAX_PRICE));

        int88 result = _instant(PricePair({ammPrice: emaAmm, index: emaIndex}));

        int256 diff = int256(uint256(emaAmm)) - int256(uint256(emaIndex));
        int256 expected = (diff * int256(WAD)) / INT_Q96;
        assertEq(int256(result), expected, "funding does not match formula");
    }

    function testFuzz_funding_monotoneInAmmPrice(uint128 emaAmmLo, uint128 bump, uint128 emaIndex) public view {
        emaAmmLo = uint128(bound(uint256(emaAmmLo), 0, MAX_PRICE / 2));
        bump = uint128(bound(uint256(bump), 0, MAX_PRICE / 2));
        emaIndex = uint128(bound(uint256(emaIndex), 0, MAX_PRICE));

        uint128 emaAmmHi = emaAmmLo + bump;

        int88 lo = _instant(PricePair({ammPrice: emaAmmLo, index: emaIndex}));
        int88 hi = _instant(PricePair({ammPrice: emaAmmHi, index: emaIndex}));

        assertGe(hi, lo, "funding not monotone in emaAmmPrice");
    }

    /*//////////////////////////////////////////////////////////////////////////
                                  INTERVAL AVERAGE
    //////////////////////////////////////////////////////////////////////////*/

    function testFuzz_funding_flatPathMatchesInstantaneousRate(int256 spread, uint256 window, uint256 dt) public view {
        spread = _bound(spread, -MAX_SPREAD, MAX_SPREAD);
        window = _bound(window, 1 minutes, 30 days);
        dt = _bound(dt, 1, 30 days);

        PricePair memory pair = _pairAt(spread);
        assertEq(
            fundingModule.funding(pair, pair, MARK, window, dt),
            fundingModule.funding(pair, pair, MARK, window, 0),
            "flat path differs from the instantaneous rate"
        );
    }

    /// @dev Splitting an interval anywhere must not change the funding charged over it, cap crossings included.
    /// forge-config: default.fuzz.runs = 256
    /// forge-config: ci.fuzz.runs = 20000
    function testFuzz_funding_additiveOverSplitIntervals(
        uint256 pct,
        uint256 multiplier,
        int256 spreadStart,
        int256 spreadEnd,
        uint128 mark,
        uint256 window,
        uint256 dt,
        uint256 split
    ) public {
        Funding module = new Funding(address(this), _bound(pct, 0, WAD), _bound(multiplier, 0, 100e18));
        spreadStart = _bound(spreadStart, -MAX_SPREAD, MAX_SPREAD);
        spreadEnd = _bound(spreadEnd, -MAX_SPREAD, MAX_SPREAD);
        window = _bound(window, 1 minutes, 30 days);
        dt = _bound(dt, 2, 30 days);
        split = _bound(split, 1, dt - 1);

        PricePair memory spots = _pairAt(spreadEnd);
        int256 decay = FixedPointMathLib.expWad(-int256(split * WAD / window));
        int256 spreadSplit = spreadEnd + (spreadStart - spreadEnd) * decay / int256(WAD);

        int256 whole = int256(module.funding(spots, _pairAt(spreadStart), mark, window, dt)) * int256(dt);
        int256 first = int256(module.funding(spots, _pairAt(spreadStart), mark, window, split)) * int256(split);
        int256 second =
            int256(module.funding(spots, _pairAt(spreadSplit), mark, window, dt - split)) * int256(dt - split);

        uint256 tolerance = 4 * dt + (_abs(whole) + _abs(first) + _abs(second)) / 1e6;
        assertApproxEqAbs(whole, first + second, tolerance, "funding depends on where the interval is split");
    }

    /// forge-config: default.fuzz.runs = 256
    /// forge-config: ci.fuzz.runs = 20000
    function testFuzz_funding_averageNeverExceedsCap(
        uint256 pct,
        uint256 multiplier,
        int256 spreadStart,
        int256 spreadEnd,
        uint128 mark,
        uint256 window,
        uint256 dt
    ) public {
        pct = _bound(pct, 0, WAD);
        Funding module = new Funding(address(this), pct, _bound(multiplier, 0, type(uint128).max));
        spreadStart = _bound(spreadStart, -MAX_SPREAD, MAX_SPREAD);
        spreadEnd = _bound(spreadEnd, -MAX_SPREAD, MAX_SPREAD);
        window = _bound(window, 1 minutes, 30 days);
        dt = _bound(dt, 1, 30 days);

        int256 result = module.funding(_pairAt(spreadEnd), _pairAt(spreadStart), mark, window, dt);

        uint256 cap = uint256(mark) * pct / Q96;
        if (cap > MAX_FUNDING) cap = MAX_FUNDING;
        assertLe(_abs(result), cap, "average exceeded the cap");
    }

    /*//////////////////////////////////////////////////////////////////////////
                                      HELPERS
    //////////////////////////////////////////////////////////////////////////*/

    function _instant(PricePair memory emas) internal view returns (int88) {
        return fundingModule.funding(PricePair({ammPrice: 0, index: 0}), emas, MARK, WINDOW, 0);
    }

    function _pairAt(int256 spread) internal pure returns (PricePair memory) {
        return PricePair({ammPrice: uint128(uint256(int256(uint256(BASE_INDEX)) + spread)), index: BASE_INDEX});
    }

    function _abs(int256 x) internal pure returns (uint256) {
        return x < 0 ? uint256(-x) : uint256(x);
    }
}
