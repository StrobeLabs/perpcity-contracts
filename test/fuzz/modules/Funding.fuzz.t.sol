// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import { INT_Q96, Q96, WAD } from "src/libraries/Constants.sol";
import { PricePair } from "src/libraries/Structs.sol";
import { Funding } from "src/modules/Funding.sol";

import { Defaults } from "../../utils/Defaults.sol";

contract FundingFuzzTest is Defaults {
    uint128 internal constant MAX_PRICE = uint128(uint256(2 ** 95) - 1);
    /// @dev With a 100%/day cap and mark == MAX_PRICE, |emaAmm - emaIndex| <= mark keeps the clamp inactive, so
    /// the module reduces to the raw WAD-scaled spread.
    uint256 internal constant MARK = MAX_PRICE;

    Funding internal fundingModule;

    function setUp() public {
        createUsers();
        fundingModule = new Funding(users.owner, WAD, WAD);
    }

    // Happy paths

    function testFuzz_funding_ZeroAtParity(uint128 ema) public view {
        ema = uint128(bound(uint256(ema), 0, MAX_PRICE));
        int88 result = fundingModule.funding(_spot(), PricePair({ ammPrice: ema, index: ema }), MARK);
        assertEq(result, int88(0), "funding non-zero at parity");
    }

    function testFuzz_funding_SignMatchesDifference(uint128 emaAmm, uint128 emaIndex) public view {
        emaAmm = uint128(bound(uint256(emaAmm), 0, MAX_PRICE));
        emaIndex = uint128(bound(uint256(emaIndex), 0, MAX_PRICE));

        int88 result = fundingModule.funding(_spot(), PricePair({ ammPrice: emaAmm, index: emaIndex }), MARK);

        if (emaAmm > emaIndex) assertGe(result, int88(0), "expected non-negative funding when amm > index");
        else if (emaAmm < emaIndex) assertLe(result, int88(0), "expected non-positive funding when amm < index");
        else assertEq(result, int88(0), "expected zero funding at parity");
    }

    function testFuzz_funding_MatchesFormula(uint128 emaAmm, uint128 emaIndex) public view {
        emaAmm = uint128(bound(uint256(emaAmm), 0, MAX_PRICE));
        emaIndex = uint128(bound(uint256(emaIndex), 0, MAX_PRICE));

        int88 result = fundingModule.funding(_spot(), PricePair({ ammPrice: emaAmm, index: emaIndex }), MARK);

        int256 diff = int256(uint256(emaAmm)) - int256(uint256(emaIndex));
        int256 expected = (diff * int256(WAD)) / INT_Q96;
        assertEq(int256(result), expected, "funding does not match formula");
    }

    function testFuzz_funding_MonotoneInAmmPrice(uint128 emaAmmLo, uint128 bump, uint128 emaIndex) public view {
        emaAmmLo = uint128(bound(uint256(emaAmmLo), 0, MAX_PRICE / 2));
        bump = uint128(bound(uint256(bump), 0, MAX_PRICE / 2));
        emaIndex = uint128(bound(uint256(emaIndex), 0, MAX_PRICE));

        uint128 emaAmmHi = emaAmmLo + bump;

        int88 lo = fundingModule.funding(_spot(), PricePair({ ammPrice: emaAmmLo, index: emaIndex }), MARK);
        int88 hi = fundingModule.funding(_spot(), PricePair({ ammPrice: emaAmmHi, index: emaIndex }), MARK);

        assertGe(hi, lo, "funding not monotone in emaAmmPrice");
    }

    function testFuzz_funding_NeverExceedsMarkBasedCap(uint128 markPrice, uint128 emaAmm, uint128 emaIndex) public {
        vm.prank(users.owner);
        fundingModule.setMaxFundingPerDayPercent(MAX_FUNDING_PER_DAY_PERCENT);
        int256 result = fundingModule.funding(_spot(), PricePair({ ammPrice: emaAmm, index: emaIndex }), markPrice);
        uint256 absoluteResult = result < 0 ? uint256(-result) : uint256(result);
        uint256 expectedCap = uint256(markPrice) * MAX_FUNDING_PER_DAY_PERCENT / Q96;
        if (expectedCap > uint256(uint88(type(int88).max))) expectedCap = uint256(uint88(type(int88).max));

        assertLe(absoluteResult, expectedCap, "funding exceeded mark-based cap");
    }

    // Helpers

    function _spot() internal pure returns (PricePair memory) {
        return PricePair({ ammPrice: 0, index: 0 });
    }
}
