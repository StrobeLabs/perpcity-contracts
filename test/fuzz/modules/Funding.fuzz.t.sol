// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {Funding} from "../../../src/modules/Funding.sol";
import {PricePair} from "../../../src/libraries/SharedStructs.sol";
import {INT_WAD, INT_Q96} from "../../../src/libraries/Constants.sol";

contract FundingFuzzTest is Test {
    Funding internal fundingModule;

    uint128 internal constant MAX_PRICE = uint128(uint256(2 ** 95) - 1);

    function setUp() public {
        fundingModule = new Funding();
    }

    function _spot() internal pure returns (PricePair memory) {
        return PricePair({ammPrice: 0, index: 0});
    }

    function testFuzz_funding_zeroAtParity(uint128 ema) public view {
        ema = uint128(bound(uint256(ema), 0, MAX_PRICE));
        int88 result = fundingModule.funding(_spot(), PricePair({ammPrice: ema, index: ema}));
        assertEq(result, int88(0), "funding non-zero at parity");
    }

    function testFuzz_funding_signMatchesDifference(uint128 emaAmm, uint128 emaIndex) public view {
        emaAmm = uint128(bound(uint256(emaAmm), 0, MAX_PRICE));
        emaIndex = uint128(bound(uint256(emaIndex), 0, MAX_PRICE));

        int88 result = fundingModule.funding(_spot(), PricePair({ammPrice: emaAmm, index: emaIndex}));

        if (emaAmm > emaIndex) assertGe(result, int88(0), "expected non-negative funding when amm > index");
        else if (emaAmm < emaIndex) assertLe(result, int88(0), "expected non-positive funding when amm < index");
        else assertEq(result, int88(0), "expected zero funding at parity");
    }

    function testFuzz_funding_matchesFormula(uint128 emaAmm, uint128 emaIndex) public view {
        emaAmm = uint128(bound(uint256(emaAmm), 0, MAX_PRICE));
        emaIndex = uint128(bound(uint256(emaIndex), 0, MAX_PRICE));

        int88 result = fundingModule.funding(_spot(), PricePair({ammPrice: emaAmm, index: emaIndex}));

        int256 diff = int256(uint256(emaAmm)) - int256(uint256(emaIndex));
        int256 expected = (diff * INT_WAD) / INT_Q96;
        assertEq(int256(result), expected, "funding does not match formula");
    }

    function testFuzz_funding_monotoneInAmmPrice(uint128 emaAmmLo, uint128 bump, uint128 emaIndex) public view {
        emaAmmLo = uint128(bound(uint256(emaAmmLo), 0, MAX_PRICE / 2));
        bump = uint128(bound(uint256(bump), 0, MAX_PRICE / 2));
        emaIndex = uint128(bound(uint256(emaIndex), 0, MAX_PRICE));

        uint128 emaAmmHi = emaAmmLo + bump;

        int88 lo = fundingModule.funding(_spot(), PricePair({ammPrice: emaAmmLo, index: emaIndex}));
        int88 hi = fundingModule.funding(_spot(), PricePair({ammPrice: emaAmmHi, index: emaIndex}));

        assertGe(hi, lo, "funding not monotone in emaAmmPrice");
    }
}
